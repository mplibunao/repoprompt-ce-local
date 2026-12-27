#!/usr/bin/env python3
"""Offline round-trip tests for the local release rollback unit.

Every case runs `local_release_archive.sh` and `local_release_restore.sh` against a
synthetic app bundle, state tree, preferences domain, and identity record inside a
temporary directory, so the real install at /Applications and the real Application
Support tree are never read or written.
"""

from __future__ import annotations

import copy
import filecmp
import gzip
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import unittest
from collections.abc import Callable
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from script_test_support import (  # noqa: E402
    FakeProcessGuard,
    directory_snapshot,
    enter_context,
    temporary_directory,
    write_executable,
)

ROOT_DIR = SCRIPT_DIR.parent
ARCHIVE_SCRIPT = SCRIPT_DIR / "local_release_archive.sh"
RESTORE_SCRIPT = SCRIPT_DIR / "local_release_restore.sh"
ENV_SCRIPT = SCRIPT_DIR / "local_release_env.sh"
PACKAGE_SCRIPT = SCRIPT_DIR / "package_app.sh"
JOURNAL_SCHEMA_TOOL = SCRIPT_DIR / "read_working_journal_schema_version.py"
INFO_PLIST_TEMPLATE = ROOT_DIR / "AppBundle" / "Info.plist.template"
DISPLAY_NAME = "RepoPrompt CE"
TAG = "local/v1.4.0-b99"
JOURNAL_SOURCE_PATH = Path("Sources/RepoPromptDomainRuntime/DomainPersistence.swift")
STATE_ARCHIVE_NAME = "application-support.tar.zst"
LEGACY_STATE_ARCHIVE_NAME = "application-support.tar.gz"


def setUpModule() -> None:
    # The archive script pipes tar through zstd and restore's tar runs zstd to read the
    # result, so without a real zstd every case would fail for a reason that hides the cause.
    if shutil.which("zstd") is None:
        raise RuntimeError(
            "These tests need the zstd command on PATH, because the rollback unit's state tarball is "
            "zstd-compressed. Install it (brew install zstd) and rerun."
        )


class LocalReleaseRollbackUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = enter_context(self, temporary_directory(prefix="repoprompt-ce-rollback-test."))
        self.install_dir = self.tmp / "Applications"
        self.app = self.install_dir / f"{DISPLAY_NAME}.app"
        self.state = self.tmp / "Application Support" / DISPLAY_NAME
        self.archive_root = self.tmp / "Archives"
        self.defaults_domain = self.tmp / "prefs" / "com.example.repoprompt.ce.test"
        self.identity_path = self.state / "local-signing-identity-v1.json"
        self.defaults_domain.parent.mkdir(parents=True, exist_ok=True)
        # An executable no process runs, under a name no process has, so the guard's name
        # prefilter never inspects the operator's live RepoPrompt processes.
        self.guard_executables = json.dumps([str(self.tmp / "guard-sentinel" / "repoprompt-ce-guard-sentinel")])
        self.source_repository = self.tmp / "source-repository"
        subprocess.run(["git", "init", "-q", str(self.source_repository)], check=True, capture_output=True)
        self.archived_commit = self.commit_journal_source(
            "struct DomainWorkingJournal: Codable {\n"
            "    static let schemaVersion = 1\n"
            "}\n"
        )

    # -- fixtures ---------------------------------------------------------------

    def commit_journal_source(self, source: str) -> str:
        path = self.source_repository / JOURNAL_SOURCE_PATH
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source, encoding="utf-8")
        subprocess.run(
            ["git", "-C", str(self.source_repository), "add", str(JOURNAL_SOURCE_PATH)],
            check=True,
            capture_output=True,
        )
        subprocess.run(
            [
                "git",
                "-C",
                str(self.source_repository),
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-qm",
                "journal schema fixture",
            ],
            check=True,
            capture_output=True,
        )
        return subprocess.run(
            ["git", "-C", str(self.source_repository), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()

    def write_app(
        self,
        *,
        build: str,
        commit: str | None,
        dirty: bool | None = False,
        git_status: str | None = "ok",
        journal_schema_version: int | None = 1,
    ) -> None:
        resources = self.app / "Contents" / "Resources"
        resources.mkdir(parents=True, exist_ok=True)
        (self.app / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
        (self.app / "Contents" / "MacOS" / "RepoPrompt").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        info = {
            "CFBundleIdentifier": "com.pvncher.repoprompt.ce",
            "CFBundleShortVersionString": "1.4.0",
            "CFBundleVersion": build,
            "RepoPromptSigningMode": "local-self-signed",
        }
        if journal_schema_version is not None:
            info["RepoPromptWorkingJournalSchemaVersion"] = journal_schema_version
        with (self.app / "Contents" / "Info.plist").open("wb") as handle:
            plistlib.dump(info, handle)
        provenance = resources / "RepoPromptProvenance.json"
        if commit is None:
            provenance.unlink(missing_ok=True)
        else:
            payload = {
                "version": 1,
                "commit": commit,
                "dirty": dirty,
                "git_status": git_status,
                "buildTimeISO": "2026-09-10T00:00:00+02:00",
            }
            provenance.write_text(json.dumps(payload), encoding="utf-8")

    def write_state(self, marker: str) -> None:
        for name in ("Settings", "Workspaces", "DebugApps", "Rollbacks"):
            (self.state / name).mkdir(parents=True, exist_ok=True)
        (self.state / "Settings" / "globalSettings.json").write_text(f'{{"marker":"{marker}"}}\n', encoding="utf-8")
        (self.state / "Workspaces" / "one.json").write_text(f"workspace-{marker}\n", encoding="utf-8")
        # Exact-name exclusions apply only at the top level, so nested content with the
        # same name remains part of the rollback unit.
        (self.state / "Workspaces" / "inner" / "DebugApps").mkdir(parents=True, exist_ok=True)
        (self.state / "Workspaces" / "inner" / "DebugApps" / "nested.json").write_text(
            f"nested-{marker}\n", encoding="utf-8"
        )
        (self.state / "DebugApps" / "marker.txt").write_text(f"debug-{marker}\n", encoding="utf-8")
        (self.state / "Rollbacks" / "marker.txt").write_text(f"rollback-{marker}\n", encoding="utf-8")
        self.identity_path.write_text(
            json.dumps(
                {
                    "certificateName": "RepoPrompt CE Local Self-Signed Code Signing",
                    "certificateSHA256": "A" * 64,
                    "schemaVersion": 1,
                    "serviceGeneration": 42,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )

    def write_defaults(self, pairs: dict[str, str]) -> None:
        self.run_defaults(["delete", str(self.defaults_domain)], check=False)
        for key, value in pairs.items():
            self.run_defaults(["write", str(self.defaults_domain), key, "-string", value])

    def write_local_archive_manifest(self, name: str) -> Path:
        tag = f"local/{name}"
        folder = self.archive_root / tag
        folder.mkdir(parents=True)
        (folder / "manifest.json").write_text(json.dumps({"tag": tag}), encoding="utf-8")
        return folder

    def write_baseline_fixture(
        self,
        *,
        defaults: dict[str, str] | None = None,
        dirty: bool | None = False,
        git_status: str | None = "ok",
        journal_schema_version: int | None = 1,
    ) -> None:
        self.write_app(
            build="38",
            commit=self.archived_commit,
            dirty=dirty,
            git_status=git_status,
            journal_schema_version=journal_schema_version,
        )
        self.write_state("original")
        effective_defaults = {"UpdateChannel": "stable"} if defaults is None else defaults
        self.write_defaults(effective_defaults)

    def read_defaults(self) -> dict[str, object]:
        export = self.tmp / "defaults-readback.plist"
        self.run_defaults(["export", str(self.defaults_domain), str(export)])
        with export.open("rb") as handle:
            return plistlib.load(handle)

    def run_defaults(self, arguments: list[str], *, check: bool = True) -> None:
        subprocess.run(["defaults", *arguments], check=check, capture_output=True)

    # -- script drivers ---------------------------------------------------------

    def environment(self, **overrides: str) -> dict[str, str]:
        env = dict(os.environ)
        env.update(
            {
                "LOCAL_PRODUCTION_INSTALL_DIR": str(self.install_dir),
                "LOCAL_PRODUCTION_APP": str(self.app),
                "LOCAL_APP_SUPPORT_DIR": str(self.state),
                "LOCAL_DEFAULTS_DOMAIN": str(self.defaults_domain),
                "LOCAL_RELEASE_ARCHIVE_ROOT": str(self.archive_root),
                "LOCAL_SIGNING_IDENTITY_REGISTRY_PATH": str(self.identity_path),
                "LOCAL_RELEASE_SOURCE_REPOSITORY": str(self.source_repository),
                "LOCAL_RELEASE_GUARD_EXECUTABLES_JSON": self.guard_executables,
            }
        )
        env.update(overrides)
        return env

    def run_script(self, script: Path, tag: str = TAG, **overrides: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(script), tag],
            cwd=ROOT_DIR,
            env=self.environment(**overrides),
            capture_output=True,
            text=True,
        )

    def archive(self, **overrides: str) -> subprocess.CompletedProcess[str]:
        result = self.run_script(ARCHIVE_SCRIPT, **overrides)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def restore(self, **overrides: str) -> subprocess.CompletedProcess[str]:
        result = self.run_script(RESTORE_SCRIPT, **overrides)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def manifest(self) -> dict:
        return json.loads((self.archive_root / TAG / "manifest.json").read_text(encoding="utf-8"))

    def state_listing(self) -> str:
        """Entries of the archived state tarball; tar detects zstd and gzip from the stream."""
        return subprocess.run(
            ["tar", "-tf", str(self.archive_root / TAG / STATE_ARCHIVE_NAME)],
            check=True,
            capture_output=True,
            text=True,
        ).stdout

    def path_without_zstd(self) -> str:
        """PATH with every directory that holds a zstd executable removed."""
        entries = [
            entry
            for entry in os.environ["PATH"].split(os.pathsep)
            if entry and shutil.which("zstd", path=entry) is None
        ]
        filtered = os.pathsep.join(entries)
        self.assertIsNone(shutil.which("zstd", path=filtered))
        return filtered

    # -- tests ------------------------------------------------------------------

    def test_package_contract_embeds_working_journal_schema_version(self) -> None:
        template = INFO_PLIST_TEMPLATE.read_text(encoding="utf-8")
        package_script = PACKAGE_SCRIPT.read_text(encoding="utf-8")

        self.assertIn(
            "<key>RepoPromptWorkingJournalSchemaVersion</key>"
            "<string>__WORKING_JOURNAL_SCHEMA_VERSION__</string>",
            template,
        )
        self.assertIn("WORKING_JOURNAL_SCHEMA_VERSION=", package_script)
        self.assertIn(
            "'<string>__WORKING_JOURNAL_SCHEMA_VERSION__</string>':"
            "'<integer>$WORKING_JOURNAL_SCHEMA_VERSION</integer>'",
            package_script,
        )
        self.assertIn('read_working_journal_schema_version.py" "$ROOT_DIR"', package_script)
        self.assertIn(
            '[[ "$PACKAGED_WORKING_JOURNAL_SCHEMA_VERSION_TYPE" == "integer" ]]',
            package_script,
        )
        self.assertIn(
            "expected exactly one integer DomainWorkingJournal.schemaVersion",
            JOURNAL_SCHEMA_TOOL.read_text(encoding="utf-8"),
        )

    def test_round_trip_reproduces_app_state_defaults_and_identity(self) -> None:
        self.assert_round_trip_reproduces_baseline()

    def test_restore_reads_the_legacy_gzip_archive_its_manifest_names(self) -> None:
        def reencode_state_as_gzip(archive_dir: Path) -> None:
            zstd_path = archive_dir / STATE_ARCHIVE_NAME
            tarball = subprocess.run(
                ["zstd", "-d", "-c", "-q", str(zstd_path)], check=True, capture_output=True
            ).stdout
            gzip_path = archive_dir / LEGACY_STATE_ARCHIVE_NAME
            gzip_path.write_bytes(gzip.compress(tarball))
            digest = hashlib.sha256(gzip_path.read_bytes()).hexdigest()
            (archive_dir / f"{LEGACY_STATE_ARCHIVE_NAME}.sha256").write_text(
                f"{digest}  {LEGACY_STATE_ARCHIVE_NAME}\n", encoding="utf-8"
            )
            (archive_dir / f"{STATE_ARCHIVE_NAME}.sha256").unlink()
            manifest_path = archive_dir / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            del manifest["files"][STATE_ARCHIVE_NAME]
            manifest["files"][LEGACY_STATE_ARCHIVE_NAME] = {"sha256": digest, "bytes": gzip_path.stat().st_size}
            manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            # An unlisted zstd file beside the listed gzip one: restore follows the manifest,
            # not the directory, so this must play no part.
            zstd_path.write_bytes(b"junk that is not a zstd stream")

        # Restore runs without zstd on PATH: a gzip archive needs no zstd, and the re-encoding
        # above runs with the normal PATH.
        self.assert_round_trip_reproduces_baseline(
            rewrite_archive=reencode_state_as_gzip, PATH=self.path_without_zstd()
        )

    def assert_round_trip_reproduces_baseline(
        self, rewrite_archive: Callable[[Path], None] | None = None, **restore_overrides: str
    ) -> None:
        """Archives the baseline, optionally rewrites it, diverges live state, restores, and compares."""
        self.write_baseline_fixture(defaults={"UpdateChannel": "stable", "RemovedLater": "yes"})
        app_before = directory_snapshot(self.app)
        state_before = directory_snapshot(self.state)

        self.archive()
        if rewrite_archive is not None:
            rewrite_archive(self.archive_root / TAG)

        # Diverge every restored surface, including keys the newer build would have added.
        self.write_app(build="39", commit="f" * 40)
        (self.state / "Settings" / "globalSettings.json").write_text('{"marker":"mutated"}\n', encoding="utf-8")
        (self.state / "Workspaces" / "one.json").unlink()
        (self.state / "Workspaces" / "added-later.json").write_text("stray\n", encoding="utf-8")
        self.identity_path.write_text("{}\n", encoding="utf-8")
        self.write_defaults({"UpdateChannel": "tip", "AddedLater": "yes"})
        # Uncaptured directories carry post-archive content that must survive the restore.
        (self.state / "DebugApps" / "marker.txt").write_text("debug-after\n", encoding="utf-8")
        (self.state / "Rollbacks" / "marker.txt").write_text("rollback-after\n", encoding="utf-8")

        self.restore(**restore_overrides)

        self.assertEqual(directory_snapshot(self.app), app_before)
        restored_state = directory_snapshot(self.state)
        for name, expected in state_before.items():
            if name.startswith(("DebugApps", "Rollbacks")):
                continue
            self.assertEqual(restored_state.get(name), expected, name)
        self.assertNotIn("Workspaces/added-later.json", restored_state)
        self.assertEqual(restored_state["DebugApps/marker.txt"], b"debug-after\n")
        self.assertEqual(restored_state["Rollbacks/marker.txt"], b"rollback-after\n")
        self.assertEqual(self.read_defaults(), {"UpdateChannel": "stable", "RemovedLater": "yes"})

    def test_manifest_records_tag_build_commit_and_timestamps(self) -> None:
        self.write_baseline_fixture()

        self.archive()
        manifest = self.manifest()

        self.assertEqual(manifest["tag"], TAG)
        self.assertEqual(manifest["app"]["build"], "38")
        self.assertEqual(manifest["app"]["commit"], self.archived_commit)
        self.assertEqual(manifest["app"]["signingMode"], "local-self-signed")
        self.assertEqual(
            manifest["applicationSupport"]["excludedNames"],
            ["DebugApps", "Rollbacks", "Conductor", "DebugApps-*"],
        )
        self.assertTrue(manifest["localSigningIdentity"]["archived"])
        self.assertIsInstance(manifest["archivedAtEpoch"], float)
        self.assertTrue(manifest["archivedAtISO"])
        for name in ("app.zip", STATE_ARCHIVE_NAME, "defaults.plist"):
            self.assertEqual(len(manifest["files"][name]["sha256"]), 64, name)
        self.assertNotIn(LEGACY_STATE_ARCHIVE_NAME, manifest["files"])
        # tar and the zstd command both read gzip too, so only the frame's magic number shows
        # that the file named .tar.zst holds zstd.
        with (self.archive_root / TAG / STATE_ARCHIVE_NAME).open("rb") as state_archive:
            self.assertEqual(state_archive.read(4), b"\x28\xb5\x2f\xfd")

    def test_bundle_schema_takes_priority_over_observed_journal_versions(self) -> None:
        self.write_baseline_fixture(journal_schema_version=1)
        journals = self.state / "DomainRuntime" / "v1" / "release-profile" / "working-journals"
        journals.mkdir(parents=True)
        (journals / "00000000-0000-0000-0000-000000000001.json").write_text(
            json.dumps({"version": 2}), encoding="utf-8"
        )

        self.archive()
        manifest = self.manifest()

        self.assertEqual(manifest["working_journal_schema_version"], 1)
        self.assertEqual(manifest["working_journal_schema_version_status"], "from_bundle")
        self.assertEqual(manifest["provenance_commit_working_journal_schema_version"], 1)
        self.assertEqual(manifest["observed_working_journal_versions"], [2])

    def test_clean_provenance_commit_supplies_legacy_bundle_schema(self) -> None:
        self.write_baseline_fixture(journal_schema_version=None)
        journals = self.state / "DomainRuntime" / "v1" / "release-profile" / "working-journals"
        journals.mkdir(parents=True)
        for index, version in enumerate((1, 2), start=1):
            name = f"00000000-0000-0000-0000-{index:012d}.json"
            (journals / name).write_text(json.dumps({"version": version}), encoding="utf-8")

        self.archive()
        manifest = self.manifest()

        self.assertEqual(manifest["working_journal_schema_version"], 1)
        self.assertEqual(manifest["working_journal_schema_version_status"], "from_commit")
        self.assertEqual(manifest["provenance_commit_working_journal_schema_version"], 1)
        self.assertEqual(manifest["observed_working_journal_versions"], [1, 2])

    def test_excluded_domain_runtime_still_reports_live_observed_journal_versions(self) -> None:
        self.write_baseline_fixture()
        journals = self.state / "DomainRuntime" / "v1" / "release-profile" / "working-journals"
        journals.mkdir(parents=True)
        (journals / "00000000-0000-0000-0000-000000000001.json").write_text(
            json.dumps({"version": 2}), encoding="utf-8"
        )

        self.archive(LOCAL_RELEASE_ARCHIVE_EXCLUDES="DebugApps:Rollbacks:Conductor:DomainRuntime")
        manifest = self.manifest()
        listing = self.state_listing().splitlines()

        top_level = {entry.removeprefix("./").split("/", 1)[0] for entry in listing}
        self.assertEqual(manifest["observed_working_journal_versions"], [2])
        self.assertNotIn("DomainRuntime", top_level)

    def test_manifest_records_unreadable_journal_without_aborting_archive(self) -> None:
        self.write_baseline_fixture()
        journals = self.state / "DomainRuntime" / "v1" / "release-profile" / "working-journals"
        journals.mkdir(parents=True)
        valid_name = "00000000-0000-0000-0000-000000000001.json"
        unreadable_name = "00000000-0000-0000-0000-000000000002.json"
        (journals / valid_name).write_text(json.dumps({"version": 2}), encoding="utf-8")
        (journals / unreadable_name).write_text('{"version":', encoding="utf-8")

        self.archive()
        manifest_path = self.archive_root / TAG / "manifest.json"
        manifest = self.manifest()

        self.assertTrue(manifest_path.is_file())
        self.assertEqual(manifest["observed_working_journal_versions"], [2])
        self.assertEqual(
            manifest["unreadable_working_journals"],
            [f"DomainRuntime/v1/release-profile/working-journals/{unreadable_name}"],
        )

    def test_manifest_records_no_observed_versions_when_no_working_journal_exists(self) -> None:
        self.write_baseline_fixture()

        self.archive()
        manifest = self.manifest()

        self.assertEqual(manifest["working_journal_schema_version"], 1)
        self.assertEqual(manifest["observed_working_journal_versions"], [])
        self.assertEqual(manifest["unreadable_working_journals"], [])

    def test_missing_bundle_schema_provenance_and_journals_records_unknown(self) -> None:
        self.write_app(build="37", commit=None, journal_schema_version=None)
        self.write_state("original")
        self.write_defaults({"UpdateChannel": "stable"})

        self.archive()
        manifest = self.manifest()

        self.assertIsNone(manifest["working_journal_schema_version"])
        self.assertEqual(manifest["working_journal_schema_version_status"], "unknown")
        self.assertIsNone(manifest["provenance_commit_working_journal_schema_version"])

    def test_dirty_provenance_and_journals_do_not_guess_archived_schema(self) -> None:
        self.write_baseline_fixture(dirty=True, journal_schema_version=None)
        journals = self.state / "DomainRuntime" / "v1" / "release-profile" / "working-journals"
        journals.mkdir(parents=True)
        (journals / "00000000-0000-0000-0000-000000000001.json").write_text(
            json.dumps({"version": 2}), encoding="utf-8"
        )

        self.archive()
        manifest = self.manifest()

        self.assertIsNone(manifest["working_journal_schema_version"])
        self.assertEqual(manifest["working_journal_schema_version_status"], "unknown")
        self.assertIsNone(manifest["provenance_commit_working_journal_schema_version"])
        self.assertEqual(manifest["observed_working_journal_versions"], [2])

    def test_archive_excludes_debug_apps_and_rollbacks_from_the_state_tarball(self) -> None:
        self.write_baseline_fixture()

        self.archive()

        listing = self.state_listing().splitlines()
        self.assertTrue(any(entry.endswith("Settings/globalSettings.json") for entry in listing))
        # Exclusion matching applies only to top-level entries.
        top_level = {entry.split("/")[1] for entry in listing if entry.startswith("./") and len(entry.split("/")) > 1}
        self.assertNotIn("DebugApps", top_level)
        self.assertNotIn("Rollbacks", top_level)
        self.assertIn("Settings", top_level)
        self.assertIn("Workspaces", top_level)

    def test_sibling_debug_profile_is_never_archived_moved_or_restored(self) -> None:
        self.write_baseline_fixture()
        old_codex = self.state / "Codex" / "Debug" / "home" / "history.jsonl"
        old_codex.parent.mkdir(parents=True)
        old_codex.write_text("old-shared-debug-codex\n", encoding="utf-8")
        sibling = self.state.parent / f"{DISPLAY_NAME} Debug"
        (sibling / "Settings").mkdir(parents=True)
        (sibling / "Settings" / "globalSettings.json").write_text('{"marker":"debug"}\n', encoding="utf-8")
        sibling_before = directory_snapshot(sibling)

        self.archive()
        listing = self.state_listing().splitlines()

        self.assertFalse(any(f"{DISPLAY_NAME} Debug" in entry for entry in listing), listing)
        self.assertIn("./Codex/Debug/home/history.jsonl", listing)
        self.assertEqual(
            self.manifest()["applicationSupport"]["excludedNames"],
            ["DebugApps", "Rollbacks", "Conductor", "DebugApps-*"],
        )
        self.assertEqual(directory_snapshot(sibling), sibling_before)

        old_codex.write_text("changed-after-archive\n", encoding="utf-8")
        (sibling / "Settings" / "globalSettings.json").write_text('{"marker":"debug-after"}\n', encoding="utf-8")
        sibling_after_change = directory_snapshot(sibling)
        self.restore()

        self.assertEqual(old_codex.read_text(encoding="utf-8"), "old-shared-debug-codex\n")
        self.assertEqual(directory_snapshot(sibling), sibling_after_change)
        self.assertEqual(sorted(path.name for path in self.state.parent.iterdir()), [DISPLAY_NAME, f"{DISPLAY_NAME} Debug"])

    def test_prefix_exclusion_survives_restore_with_post_archive_content(self) -> None:
        self.write_baseline_fixture()
        preserved = self.state / "DebugApps-foo-preserved"
        preserved.mkdir()
        marker = preserved / "marker.txt"
        marker.write_text("before-archive\n", encoding="utf-8")

        self.archive()
        listing = self.state_listing()
        self.assertNotIn("./DebugApps-foo-preserved/", listing)

        marker.write_text("after-archive\n", encoding="utf-8")
        self.restore()

        self.assertEqual(marker.read_text(encoding="utf-8"), "after-archive\n")

    def test_restore_succeeds_when_current_state_directory_is_absent(self) -> None:
        self.write_baseline_fixture(defaults={"UpdateChannel": "stable", "RemovedLater": "yes"})
        app_before = directory_snapshot(self.app)
        identity_before = self.identity_path.read_text(encoding="utf-8")
        self.archive()

        shutil.rmtree(self.state)
        self.write_app(build="39", commit="f" * 40)
        self.write_defaults({"UpdateChannel": "tip", "AddedLater": "yes"})

        result = self.restore()

        self.assertNotIn("Enumerating excluded Application Support entries", result.stdout)
        self.assertEqual(directory_snapshot(self.app), app_before)
        self.assertEqual(
            (self.state / "Settings" / "globalSettings.json").read_text(encoding="utf-8"),
            '{"marker":"original"}\n',
        )
        self.assertEqual((self.state / "Workspaces" / "one.json").read_text(encoding="utf-8"), "workspace-original\n")
        self.assertEqual(self.identity_path.read_text(encoding="utf-8"), identity_before)
        self.assertEqual(self.read_defaults(), {"UpdateChannel": "stable", "RemovedLater": "yes"})

    def test_restore_fails_when_excluded_entry_enumeration_fails(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        stub_dir = self.tmp / "failing-find"
        stub_dir.mkdir()
        find_stub = stub_dir / "find"
        write_executable(find_stub, "#!/bin/sh\nexit 73\n")

        result = self.run_script(RESTORE_SCRIPT, PATH=f"{stub_dir}:{os.environ['PATH']}")
        output = result.stdout + result.stderr

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not enumerate excluded entries", output)
        self.assertNotIn(f"\nRestored {TAG}", output)
        rescues = sorted(self.archive_root.glob("**/*.rescue-*"))
        self.assertEqual(len(rescues), 1, output)
        self.assertTrue((rescues[0] / "application-support" / "DebugApps").is_dir())

    def test_archive_refuses_identity_records_carrying_key_material(self) -> None:
        self.write_baseline_fixture()
        self.identity_path.write_text(json.dumps({"certificateName": "x", "privateKeyPEM": "-----BEGIN"}), encoding="utf-8")

        result = self.run_script(ARCHIVE_SCRIPT)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("key material", result.stdout + result.stderr)
        self.assertFalse((self.archive_root / TAG / "manifest.json").exists())

    def test_restore_refuses_a_corrupted_archive(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        app_zip = self.archive_root / TAG / "app.zip"
        app_zip.write_bytes(app_zip.read_bytes() + b"corrupt")
        state_before = directory_snapshot(self.state)

        result = self.run_script(RESTORE_SCRIPT)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checksum", result.stdout + result.stderr)
        self.assertEqual(directory_snapshot(self.state), state_before)

    def test_restore_refuses_an_incomplete_archive(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        (self.archive_root / TAG / "manifest.json").unlink()

        result = self.run_script(RESTORE_SCRIPT)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("manifest.json", result.stdout + result.stderr)

    def test_archive_keeps_the_current_and_newest_other_completed_build(self) -> None:
        self.write_app(build="100", commit=self.archived_commit)
        self.write_state("original")
        self.write_defaults({"UpdateChannel": "stable"})
        local = self.archive_root / "local"
        for build in (9, 10, 99, 101, 102):
            self.write_local_archive_manifest(f"v1.4.0-b{build}")
        missing = local / "v1.4.0-b98"
        missing.mkdir()
        empty = local / "v1.4.0-b103"
        empty.mkdir()
        (empty / "manifest.json").touch()
        rescue = self.write_local_archive_manifest("v1.4.0-b9.rescue-backup")
        link = local / "v1.4.0-b8"
        link.symlink_to(rescue)

        result = self.archive(tag="local/v1.4.0-b100")

        self.assertEqual(
            set(local.iterdir()), {local / "v1.4.0-b100", local / "v1.4.0-b102", missing, empty, rescue, link}
        )
        self.assertTrue(link.is_symlink())
        for folder in (missing, empty):
            self.assertEqual(result.stderr.count(folder.name), 1, result.stderr)

    def test_archive_refuses_a_linked_destination_before_writing(self) -> None:
        self.write_baseline_fixture()
        destination = self.archive_root / TAG
        target = destination.with_name("v1.4.0-b9")
        target.mkdir(parents=True)
        destination.symlink_to(target)

        result = self.run_script(ARCHIVE_SCRIPT)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symbolic link", result.stderr)
        self.assertEqual(list(target.iterdir()), [])

    def test_failed_checksum_verification_leaves_prior_archives_intact(self) -> None:
        self.write_baseline_fixture()
        prior = [self.write_local_archive_manifest(f"v1.4.0-b{build}") for build in (9, 10, 11)]
        write_executable(
            self.tmp / "shasum",
            '#!/bin/sh\nfor arg in "$@"; do\n    [ "$arg" = -c ] && exit 42\ndone\nexec /usr/bin/shasum "$@"\n',
        )

        result = self.run_script(ARCHIVE_SCRIPT, PATH=f"{self.tmp}{os.pathsep}{os.environ['PATH']}")

        self.assertEqual(result.returncode, 42, result.stdout + result.stderr)
        self.assertFalse((self.archive_root / TAG / "manifest.json").exists())
        self.assertTrue(all((folder / "manifest.json").is_file() for folder in prior))

    def test_archive_refuses_to_overwrite_a_completed_archive_without_opt_in(self) -> None:
        self.write_baseline_fixture()
        self.archive()

        result = self.run_script(ARCHIVE_SCRIPT)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("LOCAL_RELEASE_ARCHIVE_OVERWRITE", result.stdout + result.stderr)

        self.archive(LOCAL_RELEASE_ARCHIVE_OVERWRITE="1")

    def test_both_scripts_refuse_path_escaping_tags(self) -> None:
        self.write_baseline_fixture()
        for script in (ARCHIVE_SCRIPT, RESTORE_SCRIPT):
            for tag in ("../escape", "local/../../escape", "/absolute"):
                result = self.run_script(script, tag=tag)
                self.assertNotEqual(result.returncode, 0, f"{script.name} {tag}")
                self.assertIn("unsafe tag", result.stdout + result.stderr, f"{script.name} {tag}")

    def test_round_trip_preserves_byte_identical_state_files(self) -> None:
        self.write_baseline_fixture()
        reference = self.tmp / "reference-state"
        shutil.copytree(self.state, reference, symlinks=True)

        self.archive()
        shutil.rmtree(self.state / "Settings")
        self.restore()

        comparison = filecmp.dircmp(str(reference), str(self.state), ignore=["DebugApps", "Rollbacks"])
        self.assertEqual(comparison.left_only, [])
        self.assertEqual(comparison.diff_files, [])

    def test_nested_directory_named_like_an_exclusion_survives_archive_and_restore(self) -> None:
        self.write_baseline_fixture()
        nested = self.state / "Workspaces" / "inner" / "DebugApps" / "nested.json"

        self.archive()
        listing = self.state_listing()
        self.assertIn("Workspaces/inner/DebugApps/nested.json", listing)
        self.assertNotIn("./DebugApps/", listing)
        self.assertNotIn("./Rollbacks/", listing)

        nested.write_text("mutated\n", encoding="utf-8")
        self.restore()

        self.assertEqual(nested.read_text(encoding="utf-8"), "nested-original\n")

    def test_unreadable_manifest_refuses_before_changing_anything(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        app_before = directory_snapshot(self.app)
        state_before = directory_snapshot(self.state)
        defaults_before = self.read_defaults()

        for corruption in ("{ not json", "{}", '{"schemaVersion": 1, "tag": "other"}'):
            (self.archive_root / TAG / "manifest.json").write_text(corruption, encoding="utf-8")
            result = self.run_script(RESTORE_SCRIPT)
            self.assertNotEqual(result.returncode, 0, corruption)
            self.assertEqual(directory_snapshot(self.app), app_before, corruption)
            self.assertEqual(directory_snapshot(self.state), state_before, corruption)
            self.assertEqual(self.read_defaults(), defaults_before, corruption)
            self.assertEqual(list(self.archive_root.glob("**/*.rescue-*")), [], corruption)

    def test_manifest_without_files_or_excluded_names_refuses_and_verifies_nothing(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        manifest_path = self.archive_root / TAG / "manifest.json"
        intact = json.loads(manifest_path.read_text(encoding="utf-8"))
        # Verifying any checksum would fail with a different message than the manifest refusal.
        app_zip = self.archive_root / TAG / "app.zip"
        app_zip.write_bytes(app_zip.read_bytes() + b"corrupt")
        excluded_before = (self.state / "DebugApps" / "marker.txt").read_text(encoding="utf-8")

        def drop_files_and_excluded_names(manifest: dict) -> None:
            del manifest["files"]
            del manifest["applicationSupport"]["excludedNames"]

        def drop_the_state_archive(manifest: dict) -> None:
            del manifest["files"][STATE_ARCHIVE_NAME]

        def list_both_state_archives(manifest: dict) -> None:
            manifest["files"][LEGACY_STATE_ARCHIVE_NAME] = dict(manifest["files"][STATE_ARCHIVE_NAME])

        cases = {
            "no files or excluded names": (drop_files_and_excluded_names, "lists no archive files"),
            "neither state archive": (drop_the_state_archive, "must list exactly one state archive"),
            "both state archives": (list_both_state_archives, "must list exactly one state archive"),
        }
        for label, (damage, expected) in cases.items():
            with self.subTest(label=label):
                manifest = copy.deepcopy(intact)
                damage(manifest)
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

                result = self.run_script(RESTORE_SCRIPT)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stdout + result.stderr)
                self.assertTrue((self.state / "DebugApps").is_dir())
                self.assertEqual(
                    (self.state / "DebugApps" / "marker.txt").read_text(encoding="utf-8"), excluded_before
                )
                self.assertEqual(list(self.archive_root.glob("**/*.rescue-*")), [])

    def test_missing_zstd_leaves_a_completed_archive_untouched(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        archive_before = directory_snapshot(self.archive_root / TAG)

        result = self.run_script(ARCHIVE_SCRIPT, PATH=self.path_without_zstd(), LOCAL_RELEASE_ARCHIVE_OVERWRITE="1")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("brew install zstd", result.stdout + result.stderr)
        self.assertEqual(directory_snapshot(self.archive_root / TAG), archive_before)

    def test_missing_zstd_refuses_restore_before_moving_anything(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        # Diverge live state so a restore that got past the check would be visible.
        (self.state / "Settings" / "globalSettings.json").write_text('{"marker":"live"}\n', encoding="utf-8")
        before = self.rollback_surfaces()

        result = self.run_script(RESTORE_SCRIPT, PATH=self.path_without_zstd())

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("brew install zstd", result.stdout + result.stderr)
        # The surfaces include the rescue-directory list, so a rescue directory would show here.
        self.assertEqual(self.rollback_surfaces(), before)

    def test_failed_state_compression_leaves_no_manifest(self) -> None:
        self.write_baseline_fixture()
        stubs = {
            "zstd fails": ("zstd", "#!/bin/sh\ncat >/dev/null\nexit 1\n"),
            "tar fails": ("tar", "#!/bin/sh\nexit 1\n"),
        }
        for label, (tool, body) in stubs.items():
            with self.subTest(label=label):
                archive_dir = self.archive_root / TAG
                # Start each case from an empty directory so app.zip can only come from this run.
                shutil.rmtree(archive_dir, ignore_errors=True)
                stub_dir = self.tmp / f"failing-{tool}"
                write_executable(stub_dir / tool, body)

                result = self.run_script(ARCHIVE_SCRIPT, PATH=f"{stub_dir}{os.pathsep}{os.environ['PATH']}")

                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                # ditto writes app.zip just before the pipe, so it shows the run reached the pipe.
                self.assertTrue((archive_dir / "app.zip").is_file(), result.stdout + result.stderr)
                self.assertFalse((archive_dir / "manifest.json").exists())

    def test_restore_keeps_a_rescue_directory_and_survives_an_interrupted_run(self) -> None:
        self.write_baseline_fixture()
        self.archive()
        original_app = directory_snapshot(self.app)

        interrupted = self.run_script(RESTORE_SCRIPT, LOCAL_RELEASE_ABORT_AT_STEP="Restoring application support")
        self.assertNotEqual(interrupted.returncode, 0)
        rescues = sorted(self.archive_root.glob("**/*.rescue-*"))
        self.assertEqual(len(rescues), 1, interrupted.stdout + interrupted.stderr)
        self.assertIn(str(rescues[0]), interrupted.stdout + interrupted.stderr)
        # The interrupted run stopped after the app swap, so the rescue holds the app it
        # replaced and the pre-clear preferences export.
        self.assertTrue((rescues[0] / f"{DISPLAY_NAME}.app").is_dir())
        self.assertTrue((rescues[0] / "defaults-before-restore.plist").is_file())
        self.assertEqual(directory_snapshot(rescues[0] / f"{DISPLAY_NAME}.app"), original_app)

        succeeded = self.restore()
        rescues = sorted(self.archive_root.glob("**/*.rescue-*"))
        self.assertGreaterEqual(len(rescues), 1)
        self.assertIn("rescue-", succeeded.stdout)
        self.assertTrue(any((rescue / "application-support").is_dir() for rescue in rescues))

    def test_both_scripts_refuse_while_an_owned_process_runs_the_guarded_executable(self) -> None:
        self.write_baseline_fixture()
        self.archive()

        # A symlink, not a copy: copying a signed system binary invalidates its signature
        # and macOS kills the process immediately. The guard resolves the link, so this
        # exercises the native detector against a real process this test owns.
        fake = self.tmp / "repoprompt-mcp"
        os.symlink("/bin/sleep", fake)
        process = subprocess.Popen([str(fake), "45"])
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)

        for script in (ARCHIVE_SCRIPT, RESTORE_SCRIPT):
            result = self.run_script(
                script,
                LOCAL_RELEASE_GUARD_EXECUTABLES_JSON=json.dumps([str(fake)]),
                LOCAL_RELEASE_ARCHIVE_OVERWRITE="1",
            )
            output = result.stdout + result.stderr
            self.assertNotEqual(result.returncode, 0, script.name)
            self.assertIn("Quit RepoPrompt CE before", output, script.name)
            self.assertIn(str(process.pid), output, script.name)
        self.assertEqual(list(self.archive_root.glob("**/*.rescue-*")), [])

    def test_legacy_pattern_override_and_invalid_executable_lists_are_refused(self) -> None:
        self.write_baseline_fixture()
        cases = [
            ({"LOCAL_RELEASE_RUNNING_PROCESS_PATTERNS": "repoprompt-mcp"}, "no longer supported"),
            ({"LOCAL_RELEASE_GUARD_EXECUTABLES_JSON": "[]"}, "nonempty JSON array"),
            ({"LOCAL_RELEASE_GUARD_EXECUTABLES_JSON": '["relative/RepoPrompt"]'}, "non-absolute"),
        ]
        for overrides, message in cases:
            with self.subTest(overrides=overrides):
                result = self.run_script(ARCHIVE_SCRIPT, **overrides)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stdout + result.stderr)
                self.assertFalse((self.archive_root / TAG).exists())

    # -- native identity guard ---------------------------------------------------

    def archive_isolated_baseline(self) -> None:
        """Writes the baseline fixture and archives it through a fake process guard with nothing running."""
        self.process_guard = FakeProcessGuard(
            self.tmp / "isolated-repo",
            extra_scripts=("local_release_archive.sh", "local_release_restore.sh"),
        )
        self.write_baseline_fixture()
        result = self.run_isolated(ARCHIVE_SCRIPT.name)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def run_isolated(
        self,
        script_name: str,
        processes: list[dict[str, object]] | None = None,
        *,
        fail_enumeration: bool = False,
        **overrides: str,
    ) -> subprocess.CompletedProcess[str]:
        self.process_guard.set_processes(processes or [], fail_enumeration=fail_enumeration)
        return self.run_script(
            self.process_guard.scripts_dir / script_name,
            LOCAL_RELEASE_ARCHIVE_OVERWRITE="1",
            **self.process_guard.env,
            **overrides,
        )

    def identity_fixtures(self) -> dict[str, list[dict[str, object]]]:
        production_mcp = self.app / "Contents" / "MacOS" / "repoprompt-mcp"
        write_executable(production_mcp, "#!/bin/sh\nexit 0\n")
        cli_link = self.tmp / "RepoPrompt" / "repoprompt_ce_cli"
        cli_link.parent.mkdir(parents=True, exist_ok=True)
        cli_link.symlink_to(production_mcp)
        debug = self.state / "DebugApps-wt1" / "RepoPrompt.app" / "Contents" / "MacOS" / "RepoPrompt"
        write_executable(debug, "#!/bin/sh\nexit 0\n")
        renamed_debug_macos = self.state / "DebugApps" / "RepoPrompt.app" / "Contents" / "MacOS"
        renamed_debug = renamed_debug_macos / "RepoPromptDebug"
        renamed_debug_mcp = renamed_debug_macos / "repoprompt-mcp"
        renamed_worktree_debug = self.state / "DebugApps-wt2" / "RepoPrompt.app" / "Contents" / "MacOS" / "RepoPromptDebug"
        for executable in (renamed_debug, renamed_debug_mcp, renamed_worktree_debug):
            write_executable(executable, "#!/bin/sh\nexit 0\n")
        other_install = self.tmp / "Elsewhere" / f"{DISPLAY_NAME}.app" / "Contents" / "MacOS" / "RepoPrompt"
        write_executable(other_install, "#!/bin/sh\nexit 0\n")
        return {
            "production": [{"pid": 1101, "name": "RepoPrompt", "path": str(self.app / "Contents" / "MacOS" / "RepoPrompt")}],
            "production elsewhere": [{"pid": 1102, "name": "RepoPrompt", "path": str(other_install)}],
            "debug": [{"pid": 1103, "name": "RepoPrompt", "path": str(debug)}],
            "mcp": [{"pid": 1104, "name": "repoprompt-mcp", "path": str(production_mcp)}],
            "cli alias": [{"pid": 1105, "name": "repoprompt_ce_cli", "path": str(cli_link)}],
            "renamed debug": [{"pid": 1106, "name": "RepoPromptDebug", "path": str(renamed_debug)}],
            "renamed debug helper": [{"pid": 1107, "name": "repoprompt-mcp", "path": str(renamed_debug_mcp)}],
            "renamed worktree debug": [{"pid": 1108, "name": "RepoPromptDebug", "path": str(renamed_worktree_debug)}],
        }

    def rollback_surfaces(self) -> tuple[object, ...]:
        manifest = self.archive_root / TAG / "manifest.json"
        return (
            directory_snapshot(self.app),
            directory_snapshot(self.state),
            self.read_defaults(),
            self.identity_path.read_bytes(),
            manifest.read_bytes() if manifest.exists() else None,
            sorted(self.archive_root.glob("**/*.rescue-*")),
        )

    def test_each_running_identity_blocks_archive_and_restore_without_mutation(self) -> None:
        self.archive_isolated_baseline()
        fixtures = self.identity_fixtures()
        # Diverge live state so a restore that got past the guard would be visible.
        (self.state / "Settings" / "globalSettings.json").write_text('{"marker":"live"}\n', encoding="utf-8")

        for identity, processes in fixtures.items():
            for script in (ARCHIVE_SCRIPT, RESTORE_SCRIPT):
                with self.subTest(identity=identity, script=script.name):
                    before = self.rollback_surfaces()
                    result = self.run_isolated(script.name, processes)
                    output = result.stdout + result.stderr
                    self.assertNotEqual(result.returncode, 0, output)
                    self.assertIn("Quit RepoPrompt CE before", output)
                    self.assertIn(str(processes[0]["pid"]), output)
                    self.assertEqual(self.rollback_surfaces(), before)

    def test_debug_app_at_a_conductor_override_blocks_archive_and_restore_without_mutation(self) -> None:
        self.archive_isolated_baseline()
        (self.state / "Settings" / "globalSettings.json").write_text('{"marker":"live"}\n', encoding="utf-8")
        custom_bundle = self.tmp / "CustomDebug" / "RepoPrompt.app"
        custom_root = self.tmp / "CustomDebugRoot"
        overrides = {
            "bundle": ({"REPOPROMPT_DEBUG_APP_BUNDLE": str(custom_bundle), "REPOPROMPT_DEBUG_APP_ROOT": ""}, custom_bundle),
            "root": ({"REPOPROMPT_DEBUG_APP_BUNDLE": "", "REPOPROMPT_DEBUG_APP_ROOT": str(custom_root)}, custom_root / "RepoPrompt.app"),
        }
        for label, (environment, bundle) in overrides.items():
            macos = bundle / "Contents" / "MacOS"
            for name in ("RepoPromptDebug", "RepoPrompt", "repoprompt-mcp"):
                write_executable(macos / name, "#!/bin/sh\nexit 0\n")
            cli_alias = self.tmp / "aliases" / label / "repoprompt_ce_cli_debug"
            cli_alias.parent.mkdir(parents=True, exist_ok=True)
            cli_alias.symlink_to(macos / "repoprompt-mcp")
            identities = {
                "RepoPromptDebug": macos / "RepoPromptDebug",
                "RepoPrompt": macos / "RepoPrompt",
                "repoprompt-mcp": macos / "repoprompt-mcp",
                "repoprompt_ce_cli_debug": cli_alias,
            }
            for name, executable in identities.items():
                processes = [{"pid": 1301, "name": name, "path": str(executable)}]
                for script in (ARCHIVE_SCRIPT, RESTORE_SCRIPT):
                    with self.subTest(override=label, process=name, script=script.name):
                        before = self.rollback_surfaces()
                        result = self.run_isolated(script.name, processes, **environment)
                        output = result.stdout + result.stderr
                        self.assertNotEqual(result.returncode, 0, output)
                        self.assertIn("Quit RepoPrompt CE before", output)
                        self.assertIn("1301", output)
                        self.assertEqual(self.rollback_surfaces(), before)

    def test_restore_rechecks_before_moving_the_installed_app(self) -> None:
        self.archive_isolated_baseline()
        app_before = directory_snapshot(self.app)
        state_before = directory_snapshot(self.state)
        identity_before = self.identity_path.read_bytes()

        result = self.run_isolated(
            RESTORE_SCRIPT.name,
            [{"pid": 1201, "name": "RepoPrompt", "path": str(self.app / "Contents" / "MacOS" / "RepoPrompt"), "from_call": 2}],
        )

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("1201", output)
        self.assertEqual(self.process_guard.calls, 2)
        self.assertEqual(directory_snapshot(self.app), app_before)
        self.assertEqual(directory_snapshot(self.state), state_before)
        self.assertEqual(self.identity_path.read_bytes(), identity_before)
        rescues = sorted(self.archive_root.glob("**/*.rescue-*"))
        self.assertEqual(len(rescues), 1)
        self.assertFalse((rescues[0] / f"{DISPLAY_NAME}.app").exists())
        self.assertFalse((rescues[0] / "application-support").exists())

    def test_inspection_failure_blocks_archive_and_restore(self) -> None:
        self.archive_isolated_baseline()

        for script in (ARCHIVE_SCRIPT, RESTORE_SCRIPT):
            with self.subTest(script=script.name):
                before = self.rollback_surfaces()
                result = self.run_isolated(script.name, fail_enumeration=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("process identity inspection failed", result.stdout + result.stderr)
                self.assertEqual(self.rollback_surfaces(), before)

if __name__ == "__main__":
    unittest.main()
