#!/usr/bin/env python3
"""Focused regression tests for contribution preflight policy."""

from __future__ import annotations

import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from script_test_support import enter_context, temporary_directory, write_executable  # noqa: E402

REPO_ROOT = SCRIPT_DIR.parent
PREFLIGHT_SOURCE = REPO_ROOT / ".agents/skills/rpce-contribution-check/scripts/preflight.sh"
MAKEFILE_SOURCE = REPO_ROOT / "Makefile"
DISTRIBUTION_HTTPS_URL = "https://github.com/mplibunao/repoprompt-ce-local"
DISTRIBUTION_SSH_URL = "git@github.com:mplibunao/repoprompt-ce-local.git"


class ContributionPreflightPatternTests(unittest.TestCase):
    def test_control_plane_pattern_matches_conductor_selftest_files(self) -> None:
        makefile = MAKEFILE_SOURCE.read_text(encoding="utf-8")
        target = re.search(
            r"^conductor-selftest:\n(?P<body>(?:\t.*\n)+)",
            makefile,
            flags=re.MULTILINE,
        )
        self.assertIsNotNone(target)
        expected = set(
            re.findall(r"\bpython3\s+(Scripts/test_[A-Za-z0-9_]+\.py)\b", target.group("body"))
        )

        preflight = PREFLIGHT_SOURCE.read_text(encoding="utf-8")
        assignment = re.search(r"local control_plane_paths_pattern='([^']+)'", preflight)
        self.assertIsNotNone(assignment)
        pattern = assignment.group(1)
        listed = {
            path.replace(r"\.", ".")
            for path in re.findall(r"Scripts/test_[A-Za-z0-9_]+\\\.py", pattern)
        }
        matched = {
            path.relative_to(REPO_ROOT).as_posix()
            for path in (REPO_ROOT / "Scripts").glob("test_*.py")
            if re.fullmatch(pattern, path.relative_to(REPO_ROOT).as_posix())
        }

        self.assertEqual(listed, expected)
        self.assertEqual(matched, expected)
        # The shared fixture module drives every suite above, so a change to it alone must
        # still select the conductor self-test lane.
        self.assertIsNotNone(re.fullmatch(pattern, "Scripts/script_test_support.py"))


class ContributionPreflightRemoteGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = enter_context(self, temporary_directory())
        self.repo = self.tmp / "repo"
        self.repo.mkdir()

        self.git("init", "-q")
        self.git("symbolic-ref", "HEAD", "refs/heads/main")
        self.git("config", "user.name", "Preflight Test")
        self.git("config", "user.email", "preflight@example.invalid")

        self.preflight = self.repo / ".agents/skills/rpce-contribution-check/scripts/preflight.sh"
        self.preflight.parent.mkdir(parents=True)
        shutil.copy2(PREFLIGHT_SOURCE, self.preflight)

        (self.repo / "Makefile").write_text("guardrails:\n\t@:\n", encoding="utf-8")
        (self.repo / "README.md").write_text("fixture\n", encoding="utf-8")

        self.bin_dir = self.repo / ".test-bin"
        self.bin_dir.mkdir()
        write_executable(
            self.bin_dir / "gitleaks",
            "#!/bin/sh\nexit 0\n",
            executable_bits=stat.S_IXUSR,
        )

        self.git("add", ".")
        self.git("commit", "-q", "-m", "fixture baseline")

    def git(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["git", *arguments],
            cwd=self.repo,
            text=True,
            capture_output=True,
            check=True,
        )

    def prepare_push_branch(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-q", "-c", "port/123-fixture")

    def install_config_sensitive_gitleaks(self) -> None:
        write_executable(
            self.bin_dir / "gitleaks",
            "#!/bin/sh\n"
            'config=""\n'
            'target=""\n'
            'while [ "$#" -gt 0 ]; do\n'
            '  case "$1" in\n'
            '    --config) config="$2"; shift 2 ;;\n'
            '    *) target="$1"; shift ;;\n'
            "  esac\n"
            "done\n"
            'if [ -n "$config" ] && [ ! -f "$config" ]; then exit 2; fi\n'
            'if [ -n "$config" ] && grep -q "^allow_all = true$" "$config"; then exit 0; fi\n'
            'if [ -f "$target/secret.txt" ] '
            '&& grep -q "staged-secret-value" "$target/secret.txt"; then exit 1; fi\n'
            "exit 0\n",
        )

    def commit_strict_gitleaks_config(self) -> Path:
        config = self.repo / ".gitleaks.toml"
        config.write_text("allow_all = false\n", encoding="utf-8")
        self.git("add", ".gitleaks.toml")
        self.git("commit", "-q", "-m", "add strict gitleaks config")
        return config

    def run_preflight(self, mode: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env['PATH']}"
        return subprocess.run(
            [str(self.preflight), mode],
            cwd=self.repo,
            env=env,
            text=True,
            capture_output=True,
            check=False,
        )

    @staticmethod
    def output(result: subprocess.CompletedProcess[str]) -> str:
        return result.stdout + result.stderr

    def test_commit_allows_repository_without_remotes(self) -> None:
        result = self.run_preflight("commit")

        self.assertEqual(result.returncode, 0, self.output(result))

    def test_commit_allows_distribution_https_origin(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)

        result = self.run_preflight("commit")

        self.assertEqual(result.returncode, 0, self.output(result))

    def test_commit_allows_distribution_ssh_origin(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_SSH_URL)

        result = self.run_preflight("commit")

        self.assertEqual(result.returncode, 0, self.output(result))

    def test_commit_rejects_old_fork_origin(self) -> None:
        offending_url = "https://github.com/mplibunao/repoprompt-ce.git"
        self.git("remote", "add", "origin", offending_url)

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn(offending_url, self.output(result))

    def test_commit_rejects_upstream_push_url(self) -> None:
        offending_url = "git@github.com:repoprompt/repoprompt-ce.git"
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("config", "remote.origin.pushurl", offending_url)

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn(offending_url, self.output(result))

    def test_commit_rejects_second_upstream_push_url(self) -> None:
        offending_url = "git@github.com:repoprompt/repoprompt-ce.git"
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("config", "--add", "remote.origin.pushurl", DISTRIBUTION_HTTPS_URL)
        self.git("config", "--add", "remote.origin.pushurl", offending_url)

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn(offending_url, self.output(result))

    def test_commit_allows_two_distribution_push_urls(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("config", "--add", "remote.origin.pushurl", DISTRIBUTION_HTTPS_URL)
        self.git("config", "--add", "remote.origin.pushurl", DISTRIBUTION_SSH_URL)

        result = self.run_preflight("commit")

        self.assertEqual(result.returncode, 0, self.output(result))

    def test_commit_ignores_unstaged_gitleaks_allowlist_broadening(self) -> None:
        self.install_config_sensitive_gitleaks()
        config = self.commit_strict_gitleaks_config()
        secret = self.repo / "secret.txt"
        secret.write_text("staged-secret-value\n", encoding="utf-8")
        self.git("add", "secret.txt")
        config.write_text("allow_all = true\n", encoding="utf-8")

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))

    def test_commit_honours_staged_gitleaks_config_change(self) -> None:
        self.install_config_sensitive_gitleaks()
        config = self.commit_strict_gitleaks_config()
        secret = self.repo / "secret.txt"
        secret.write_text("staged-secret-value\n", encoding="utf-8")
        config.write_text("allow_all = true\n", encoding="utf-8")
        self.git("add", "secret.txt", ".gitleaks.toml")

        result = self.run_preflight("commit")

        self.assertEqual(result.returncode, 0, self.output(result))

    def test_commit_rejects_and_names_non_origin_remote(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("remote", "add", "upstream", "https://example.invalid/upstream.git")

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn("upstream", self.output(result))
        self.assertIn("only 'origin' is allowed", self.output(result))

    def test_commit_fails_closed_when_git_remote_listing_fails(self) -> None:
        self.git("remote", "add", "origin", DISTRIBUTION_HTTPS_URL)
        self.git("remote", "add", "upstream", "https://example.invalid/upstream.git")

        real_git = shutil.which("git")
        self.assertIsNotNone(real_git)
        write_executable(
            self.bin_dir / "git",
            "#!/bin/sh\n"
            'if [ "$#" -eq 1 ] && [ "$1" = remote ]; then exit 128; fi\n'
            f'exec {shlex.quote(str(real_git))} "$@"\n',
            executable_bits=stat.S_IXUSR,
        )

        result = self.run_preflight("commit")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn("failed to list Git remotes", self.output(result))
        self.assertNotIn("unexpected Git remote(s)", self.output(result))

    def test_push_reports_origin_main_fallback_provenance(self) -> None:
        self.prepare_push_branch()

        result = self.run_preflight("push")

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("Comparison base provenance: origin_main_fallback", self.output(result))

    def test_push_exempts_only_untracked_plans_from_clean_tree_check(self) -> None:
        self.prepare_push_branch()
        plans = self.repo / "docs/plans"
        plans.mkdir(parents=True)
        (plans / "local-plan.md").write_text("local plan\n", encoding="utf-8")

        result = self.run_preflight("push")

        self.assertEqual(result.returncode, 0, self.output(result))

        stray = self.repo / "docs/stray.md"
        stray.write_text("stray\n", encoding="utf-8")

        result = self.run_preflight("push")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn("?? docs/stray.md", self.output(result))
        self.assertNotIn("local-plan.md", self.output(result))

        # Unstaging a committed plan leaves HEAD holding it, so the staged deletion must block.
        stray.unlink()
        (plans / "committed-plan.md").write_text("committed plan\n", encoding="utf-8")
        self.git("add", "docs/plans/committed-plan.md")
        self.git("commit", "-q", "-m", "commit a plan by mistake")
        self.git("rm", "-q", "--cached", "docs/plans/committed-plan.md")

        result = self.run_preflight("push")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn("D  docs/plans/committed-plan.md", self.output(result))

    def test_push_scans_without_config_when_range_tip_deletes_it(self) -> None:
        self.install_config_sensitive_gitleaks()
        self.git("add", ".test-bin/gitleaks")
        self.git("commit", "-q", "-m", "install config-sensitive gitleaks fixture")
        self.commit_strict_gitleaks_config()
        self.prepare_push_branch()
        self.git("rm", ".gitleaks.toml")
        self.git("commit", "-q", "-m", "delete gitleaks config")

        result = self.run_preflight("push")

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("Scan outgoing commit range for secrets", self.output(result))

    def run_lane_for_change(
        self, relative_path: str, mode: str = "pr-ready", moved_from: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        (self.repo / "Makefile").write_text(
            "guardrails:\n\t@:\n\n"
            "conductor-selftest:\n\t@echo CONDUCTOR_SELFTEST_SELECTED\n\n"
            "dev-smoke-launch:\n\t@echo DEBUG_APP_SMOKE_SELECTED\n\n"
            "dev-lint:\n\t@:\n\n"
            "dev-test:\n\t@echo ROOT_TESTS_SELECTED\n\n"
            "dev-provider-test:\n\t@:\n\n"
            "xcode-validate:\n\t@:\n\n"
            "dev-swift-build:\n\t@echo $(PRODUCT)_BUILD_SELECTED\n",
            encoding="utf-8",
        )
        self.git("add", "Makefile")
        if moved_from:
            original = self.repo / moved_from
            original.parent.mkdir(parents=True, exist_ok=True)
            original.write_text("changed\n", encoding="utf-8")
            self.git("add", moved_from)
        self.git("commit", "-q", "-m", "fixture make targets")
        self.prepare_push_branch()
        changed = self.repo / relative_path
        changed.parent.mkdir(parents=True, exist_ok=True)
        if moved_from:
            self.git("mv", moved_from, relative_path)
        else:
            changed.write_text("changed\n", encoding="utf-8")
            self.git("add", relative_path)
        self.git("commit", "-q", "-m", f"change {relative_path}")
        return self.run_preflight(mode)

    def test_pr_ready_selects_conductor_selftest_for_each_process_guard_script(self) -> None:
        for relative_path in (
            "Scripts/debug_app_process.py",
            "Scripts/install_local_production.sh",
            "Scripts/load_release_metadata.sh",
            "Scripts/local_release_env.sh",
            "Scripts/local_release_archive.sh",
            "Scripts/local_release_restore.sh",
        ):
            with self.subTest(path=relative_path):
                # Each path needs its own repository so only that change is outgoing.
                self.setUp()
                result = self.run_lane_for_change(relative_path)
                self.assertEqual(result.returncode, 0, self.output(result))
                self.assertIn("CONDUCTOR_SELFTEST_SELECTED", self.output(result))

    def test_pr_ready_does_not_select_conductor_selftest_for_docs_only_change(self) -> None:
        result = self.run_lane_for_change("docs/releasing.md")

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("Computed outgoing range", self.output(result))
        self.assertNotIn("CONDUCTOR_SELFTEST_SELECTED", self.output(result))

    def test_pr_ready_tests_and_builds_what_a_dependency_change_reaches(self) -> None:
        tests, app, mcp = (
            "ROOT_TESTS_SELECTED",
            "RepoPrompt_BUILD_SELECTED",
            "repoprompt-mcp_BUILD_SELECTED",
        )
        for relative_path, expected in (
            ("Sources/RepoPromptDomainRuntime/DomainPersistence.swift", {tests, app, mcp}),
            ("Sources/CSwiftPCRE2/bridge.c", {tests, app, mcp}),
            ("Package.resolved", {tests, app, mcp}),
            ("Sources/RepoPromptWorkspaceCore/Search.swift", {tests, app}),
            ("Packages/RepoPromptAgentProviders/Sources/Provider.swift", {tests, app}),
            ("Vendor/UniversalCharsetDetection/Package.swift", {tests, app}),
            ("docs/spec/mcp-domain-canonical-tool-definitions.generated.json", {tests}),
        ):
            with self.subTest(path=relative_path):
                self.setUp()
                result = self.run_lane_for_change(relative_path)
                self.assertEqual(result.returncode, 0, self.output(result))
                selected = {lane for lane in (tests, app, mcp) if lane in self.output(result)}
                self.assertEqual(selected, expected)

    def test_pr_ready_tests_and_builds_after_a_file_moves_out_of_sources(self) -> None:
        result = self.run_lane_for_change(
            "docs/bridge.c", moved_from="Sources/CSwiftPCRE2/bridge.c"
        )

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("ROOT_TESTS_SELECTED", self.output(result))
        self.assertIn("repoprompt-mcp_BUILD_SELECTED", self.output(result))

    def test_candidate_selects_debug_app_smoke_for_packaging_change(self) -> None:
        result = self.run_lane_for_change("Scripts/package_app.sh", mode="candidate")

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("DEBUG_APP_SMOKE_SELECTED", self.output(result))

    def test_candidate_does_not_select_debug_app_smoke_for_docs_only_change(self) -> None:
        result = self.run_lane_for_change("docs/releasing.md", mode="candidate")

        self.assertEqual(result.returncode, 0, self.output(result))
        self.assertIn("Candidate preflight passed.", self.output(result))
        self.assertNotIn("DEBUG_APP_SMOKE_SELECTED", self.output(result))

    def test_push_rejects_and_names_non_origin_remote(self) -> None:
        self.prepare_push_branch()
        self.git("remote", "add", "upstream", "https://example.invalid/upstream.git")

        result = self.run_preflight("push")

        self.assertNotEqual(result.returncode, 0, self.output(result))
        self.assertIn("unexpected Git remote(s): upstream", self.output(result))


if __name__ == "__main__":
    unittest.main()
