#!/usr/bin/env bash
# Capture the rollback unit for one promoted local build: the installed app bundle, the
# app's Application Support state, its preferences domain, and the local signing identity
# record. `Scripts/local_release_restore.sh` consumes what this writes.
set -euo pipefail

# shellcheck source=Scripts/local_release_env.sh
source "$(dirname "${BASH_SOURCE[0]}")/local_release_env.sh"

LOCAL_RELEASE_ARCHIVE_OVERWRITE="${LOCAL_RELEASE_ARCHIVE_OVERWRITE:-0}"
# Top-level Application Support entries left out of the state tarball. A trailing `*`
# matches names by prefix; every other rule is an exact name.
IFS=':' read -r -a EXCLUDED_STATE_NAMES <<<"${LOCAL_RELEASE_ARCHIVE_EXCLUDES:-DebugApps:Rollbacks:Conductor:DebugApps-*}"

APP_ARCHIVE_NAME="app.zip"
STATE_ARCHIVE_NAME="application-support.tar.zst"
LEGACY_STATE_ARCHIVE_NAME="application-support.tar.gz"
DEFAULTS_ARCHIVE_NAME="defaults.plist"
IDENTITY_ARCHIVE_NAME="local-signing-identity-v1.json"

resolve_release_tag "$(basename "$0")" "${1:-}"
MANIFEST_PATH="$ARCHIVE_DIR/manifest.json"

# A link to an older build would overwrite that build's files with a different tag.
[[ ! -L "$ARCHIVE_DIR" ]] ||
    fail "$ARCHIVE_DIR is a symbolic link. Nothing was archived. Move the link aside and retry."
[[ -d "$LOCAL_PRODUCTION_APP" ]] || fail "No installed app bundle at $LOCAL_PRODUCTION_APP."
[[ -d "$LOCAL_APP_SUPPORT_DIR" ]] || fail "No application support directory at $LOCAL_APP_SUPPORT_DIR."
require_no_running_repoprompt_processes "archiving"
# Checked before anything is created or removed, so a missing tool never invalidates a
# completed archive under LOCAL_RELEASE_ARCHIVE_OVERWRITE=1.
command -v zstd >/dev/null ||
    fail "zstd is required to write $STATE_ARCHIVE_NAME. Install zstd (brew install zstd), ensure it is on PATH, and retry; nothing was archived."
if [[ -e "$MANIFEST_PATH" && "$LOCAL_RELEASE_ARCHIVE_OVERWRITE" != "1" ]]; then
    fail "Archive $ARCHIVE_DIR already holds a manifest. Set LOCAL_RELEASE_ARCHIVE_OVERWRITE=1 to replace it."
fi

# An explicit operand list confines exclusion matching to top-level entries and keeps
# identically named nested content in the archive.
ENTRY_LIST="$(mktemp "${TMPDIR:-/tmp}/repoprompt-ce-archive-entries.XXXXXX")"
trap 'rm -f "$ENTRY_LIST"' EXIT
find "$LOCAL_APP_SUPPORT_DIR" -mindepth 1 -maxdepth 1 -print0 >"$ENTRY_LIST" ||
    fail "Could not enumerate $LOCAL_APP_SUPPORT_DIR."
TAR_OPERANDS=()
while IFS= read -r -d '' entry; do
    base="${entry##*/}"
    matches_excluded_state_name "$base" "${EXCLUDED_STATE_NAMES[@]}" || TAR_OPERANDS+=("./$base")
done <"$ENTRY_LIST"
(( ${#TAR_OPERANDS[@]} > 0 )) || fail "Every top-level entry of $LOCAL_APP_SUPPORT_DIR is excluded; nothing to archive."

mkdir -p "$ARCHIVE_DIR"
# manifest.json is written last, so its absence marks an incomplete archive and the restore
# side can refuse one without a separate completion flag.
rm -f "$MANIFEST_PATH"

step "Archiving app bundle from $LOCAL_PRODUCTION_APP"
rm -f "$ARCHIVE_DIR/$APP_ARCHIVE_NAME"
ditto -c -k --keepParent "$LOCAL_PRODUCTION_APP" "$ARCHIVE_DIR/$APP_ARCHIVE_NAME"

step "Archiving application support state (excluding top-level ${EXCLUDED_STATE_NAMES[*]})"
# zstd -o refuses an existing file, and an earlier gzip archive of this tag must not leave
# its tarball beside the new one.
rm -f "$ARCHIVE_DIR/$STATE_ARCHIVE_NAME" "$ARCHIVE_DIR/$STATE_ARCHIVE_NAME.sha256" \
    "$ARCHIVE_DIR/$LEGACY_STATE_ARCHIVE_NAME" "$ARCHIVE_DIR/$LEGACY_STATE_ARCHIVE_NAME.sha256"
# pipefail fails the script when either side fails, before the manifest is written.
tar -cf - -C "$LOCAL_APP_SUPPORT_DIR" "${TAR_OPERANDS[@]}" |
    zstd -T0 -3 -q -o "$ARCHIVE_DIR/$STATE_ARCHIVE_NAME"

step "Exporting preferences domain $LOCAL_DEFAULTS_DOMAIN"
rm -f "$ARCHIVE_DIR/$DEFAULTS_ARCHIVE_NAME"
defaults export "$LOCAL_DEFAULTS_DOMAIN" "$ARCHIVE_DIR/$DEFAULTS_ARCHIVE_NAME"

IDENTITY_ARCHIVED=0
rm -f "$ARCHIVE_DIR/$IDENTITY_ARCHIVE_NAME" "$ARCHIVE_DIR/$IDENTITY_ARCHIVE_NAME.sha256"
if [[ -f "$LOCAL_SIGNING_IDENTITY_REGISTRY_PATH" ]]; then
    step "Archiving local signing identity record"
    # The record is public identity metadata (the signing Team ID and Keychain service name,
    # or for a self-signed install the certificate name, leaf SHA-256, and service generation)
    # and the private key stays in the Keychain, so it is copied whole. Refuse the copy if a
    # future schema ever carries key material.
    IDENTITY_PATH="$LOCAL_SIGNING_IDENTITY_REGISTRY_PATH" python3 - <<'PY'
import json
import os
import sys

path = os.environ["IDENTITY_PATH"]
with open(path, encoding="utf-8") as handle:
    record = json.load(handle)
if not isinstance(record, dict):
    sys.exit(f"ERROR: {path} is not a JSON object.")
forbidden = ("privatekey", "secret", "password", "passphrase", "pkcs12", "p12", "pem", "keydata")
offending = sorted(key for key in record if any(token in key.lower() for token in forbidden))
if offending:
    sys.exit(f"ERROR: refusing to archive {path}; it carries key material fields: {offending}")
PY
    cp -p "$LOCAL_SIGNING_IDENTITY_REGISTRY_PATH" "$ARCHIVE_DIR/$IDENTITY_ARCHIVE_NAME"
    chmod 600 "$ARCHIVE_DIR/$IDENTITY_ARCHIVE_NAME"
    IDENTITY_ARCHIVED=1
else
    printf 'No local signing identity record at %s; recording it as absent.\n' \
        "$LOCAL_SIGNING_IDENTITY_REGISTRY_PATH"
fi

step "Writing and verifying archive checksums"
ARCHIVE_FILES=("$APP_ARCHIVE_NAME" "$STATE_ARCHIVE_NAME" "$DEFAULTS_ARCHIVE_NAME")
if (( IDENTITY_ARCHIVED )); then
    ARCHIVE_FILES+=("$IDENTITY_ARCHIVE_NAME")
fi
(
    cd "$ARCHIVE_DIR"
    for name in "${ARCHIVE_FILES[@]}"; do
        shasum -a 256 "$name" >"$name.sha256"
    done
    shasum -a 256 -c "${ARCHIVE_FILES[@]/%/.sha256}"
)

ARCHIVE_TAG="$TAG" \
    ARCHIVE_DIR="$ARCHIVE_DIR" \
    ARCHIVE_APP_PATH="$LOCAL_PRODUCTION_APP" \
    ARCHIVE_REPOSITORY_PATH="${LOCAL_RELEASE_SOURCE_REPOSITORY:-$LOCAL_RELEASE_ROOT_DIR}" \
    ARCHIVE_STATE_PATH="$LOCAL_APP_SUPPORT_DIR" \
    ARCHIVE_DEFAULTS_DOMAIN="$LOCAL_DEFAULTS_DOMAIN" \
    ARCHIVE_IDENTITY_PATH="$LOCAL_SIGNING_IDENTITY_REGISTRY_PATH" \
    ARCHIVE_IDENTITY_PRESENT="$IDENTITY_ARCHIVED" \
    ARCHIVE_EXCLUDES="$(printf '%s\n' ${EXCLUDED_STATE_NAMES[@]+"${EXCLUDED_STATE_NAMES[@]}"})" \
    python3 - "${ARCHIVE_FILES[@]}" <<'PY'
from __future__ import annotations

from datetime import datetime, timezone
from pathlib import Path
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from uuid import UUID

archive_dir = Path(os.environ["ARCHIVE_DIR"])
app_path = Path(os.environ["ARCHIVE_APP_PATH"])
repository_path = Path(os.environ["ARCHIVE_REPOSITORY_PATH"])
state_path = Path(os.environ["ARCHIVE_STATE_PATH"])


def info_plist_value(key: str) -> str | None:
    try:
        with (app_path / "Contents" / "Info.plist").open("rb") as handle:
            value = plistlib.load(handle).get(key)
    except (OSError, plistlib.InvalidFileException):
        return None
    return value if isinstance(value, str) else None


def info_plist_integer(key: str) -> int | None:
    try:
        with (app_path / "Contents" / "Info.plist").open("rb") as handle:
            value = plistlib.load(handle).get(key)
    except (OSError, plistlib.InvalidFileException):
        return None
    return value if type(value) is int else None


def bundle_provenance() -> dict | None:
    path = app_path / "Contents" / "Resources" / "RepoPromptProvenance.json"
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    return payload if isinstance(payload, dict) else None


def checksum(name: str) -> str | None:
    sidecar = archive_dir / f"{name}.sha256"
    if not sidecar.is_file():
        return None
    return sidecar.read_text(encoding="utf-8").split(maxsplit=1)[0]


def provenance_commit_working_journal_schema_version(provenance: dict | None) -> int | None:
    record = provenance or {}
    if record.get("dirty") is not False or record.get("git_status") != "ok":
        return None

    commit = record.get("commit")
    if not isinstance(commit, str) or re.fullmatch(r"[0-9a-fA-F]{40}", commit) is None:
        return None

    source_path = "Sources/RepoPromptDomainRuntime/DomainPersistence.swift"
    try:
        result = subprocess.run(
            ["git", "-C", str(repository_path), "show", "--no-ext-diff", "--no-textconv", f"{commit}:{source_path}"],
            capture_output=True,
            text=True,
        )
    except OSError:
        return None
    if result.returncode != 0:
        return None

    declarations = re.findall(
        r"(?ms)^struct DomainWorkingJournal: Codable \{\n(?P<body>.*?)(?=^\})",
        result.stdout,
    )
    matches = [
        match
        for declaration in declarations
        for match in re.findall(r"(?m)^[ \t]+static let schemaVersion[ \t]*=[ \t]*([0-9]+)[ \t]*$", declaration)
    ]
    return int(matches[0]) if len(matches) == 1 else None


def archived_working_journal_schema_version(commit_version: int | None) -> tuple[int | None, str]:
    bundled_version = info_plist_integer("RepoPromptWorkingJournalSchemaVersion")
    if bundled_version is not None:
        return bundled_version, "from_bundle"
    if commit_version is not None:
        return commit_version, "from_commit"
    return None, "unknown"


def observed_working_journal_versions() -> tuple[list[int], list[str]]:
    versions: set[int] = set()
    unreadable: list[str] = []
    journals_root = state_path / "DomainRuntime" / "v1"
    for journal_path in journals_root.glob("*/working-journals/*.json"):
        relative_path = journal_path.relative_to(state_path)
        # UUID validation prevents unrelated JSON from being treated as a working journal.
        try:
            UUID(journal_path.stem)
        except ValueError:
            continue
        # An unreadable journal cannot establish a version, but it must not invalidate the
        # rollback unit; the manifest keeps it visible during promotion review.
        if not journal_path.is_file():
            unreadable.append(str(relative_path))
            continue
        try:
            payload = json.loads(journal_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            unreadable.append(str(relative_path))
            continue
        version = payload.get("version") if isinstance(payload, dict) else None
        if type(version) is not int:
            unreadable.append(str(relative_path))
            continue
        versions.add(version)
    return sorted(versions), sorted(unreadable)


def has_matching_manifest(directory: Path) -> bool:
    path = directory / "manifest.json"
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            return False
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        return False
    return isinstance(record, dict) and record.get("tag") == f"local/{directory.name}"


def prune_local_archives() -> None:
    pattern = re.compile(r"v([0-9]+\.[0-9]+\.[0-9]+)-b([0-9]+)")
    if os.environ["ARCHIVE_TAG"] != f"local/{archive_dir.name}" or not pattern.fullmatch(archive_dir.name):
        return

    # A rollback can put a lower build back in production. Always keep the archive we just wrote.
    order = {}
    with os.scandir(archive_dir.parent) as entries:
        for entry in entries:
            match = pattern.fullmatch(entry.name)
            if not match or not entry.is_dir(follow_symlinks=False):
                continue
            if not has_matching_manifest(Path(entry.path)):
                print(f"WARNING: skipping {entry.name} because manifest.json is missing or invalid.", file=sys.stderr)
                continue

            version, build = match.groups()
            version_parts = tuple(int(part) for part in version.split("."))
            order[entry.name] = (entry.name == archive_dir.name, int(build), version_parts)

    names = sorted(order, key=order.get, reverse=True)
    print("Keeping archives:", *names[:2])
    for name in names[2:]:
        try:
            shutil.rmtree(archive_dir.parent / name)
            print(f"Removed archive: {name}")
        except OSError as error:
            print(f"WARNING: could not remove {name}: {error}", file=sys.stderr)


files = sys.argv[1:]
provenance = bundle_provenance()
observed_journal_versions, unreadable_journals = observed_working_journal_versions()
provenance_commit_journal_schema_version = provenance_commit_working_journal_schema_version(provenance)
journal_schema_version, journal_schema_version_status = archived_working_journal_schema_version(
    provenance_commit_journal_schema_version
)
now = time.time()
manifest = {
    "schemaVersion": 1,
    "tag": os.environ["ARCHIVE_TAG"],
    "working_journal_schema_version": journal_schema_version,
    "working_journal_schema_version_status": journal_schema_version_status,
    "provenance_commit_working_journal_schema_version": provenance_commit_journal_schema_version,
    "observed_working_journal_versions": observed_journal_versions,
    "unreadable_working_journals": unreadable_journals,
    "archivedAtEpoch": now,
    "archivedAtISO": datetime.fromtimestamp(now, timezone.utc).astimezone().isoformat(timespec="seconds"),
    "app": {
        "sourcePath": str(app_path),
        "bundleIdentifier": info_plist_value("CFBundleIdentifier"),
        "shortVersion": info_plist_value("CFBundleShortVersionString"),
        "build": info_plist_value("CFBundleVersion"),
        "signingMode": info_plist_value("RepoPromptSigningMode"),
        "commit": (provenance or {}).get("commit"),
        "provenanceBuildTimeISO": (provenance or {}).get("buildTimeISO"),
    },
    "applicationSupport": {
        "sourcePath": os.environ["ARCHIVE_STATE_PATH"],
        "excludedNames": [name for name in os.environ["ARCHIVE_EXCLUDES"].splitlines() if name],
    },
    "defaults": {"domain": os.environ["ARCHIVE_DEFAULTS_DOMAIN"]},
    "localSigningIdentity": {
        "sourcePath": os.environ["ARCHIVE_IDENTITY_PATH"],
        "archived": os.environ["ARCHIVE_IDENTITY_PRESENT"] == "1",
    },
    "files": {name: {"sha256": checksum(name), "bytes": (archive_dir / name).stat().st_size} for name in files},
}
manifest_path = archive_dir / "manifest.json"
descriptor, temporary = tempfile.mkstemp(dir=archive_dir, prefix=".manifest.")
try:
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(temporary, manifest_path)
finally:
    Path(temporary).unlink(missing_ok=True)

print(f"Manifest: {manifest_path}")
print(f"  build {manifest['app']['build']}  commit {manifest['app']['commit']}")

try:
    prune_local_archives()
except OSError as error:
    print(f"WARNING: could not list archives in {archive_dir.parent}: {error}", file=sys.stderr)
PY

printf '\nArchived %s to %s\n' "$TAG" "$ARCHIVE_DIR"
