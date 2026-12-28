# Local promotion

A promoted build is the locally signed production app at `/Applications/RepoPrompt CE.app`,
packaged from a pushed `main` commit, accepted against a live matrix, and recorded as an
annotated `local/v<version>-b<build>` tag with a GitHub Release receipt. Promote with MP
present; the previous install and its state are archived first so the step is reversible.

## zstd setup

Local rollback archives and restores require the `zstd` executable on `PATH`.
Install it with your package manager. With Homebrew:

```bash
brew install zstd
```

An existing Nix or other installation works too. Run `zstd --version` in the
shell that will run the release commands to check that it's available.

## Promotion procedure

Before you start:

- The [rollback unit](#rollback-unit) restore has been rehearsed on this machine since the
  last change to the archive format or to how restore extracts it.
- `main` is pushed at the commit to promote, which is the tip of a landed release candidate
  ([`CONTRIBUTING.md`](../CONTRIBUTING.md), "Landing"), and the tracked tree is clean, so
  [build provenance](#build-provenance) records that commit with `dirty: false`.
- `BUILD_NUMBER` in [`version.env`](../version.env) is one more than the build of the newest
  `local/v<version>-b<build>` tag. When `main` doesn't have that yet, a `chore/local-build-<N>`
  pull request sets it and lands with the batch the promotion request lands
  ([`CONTRIBUTING.md`](../CONTRIBUTING.md), "Landing").
- [zstd](#zstd-setup) is on `PATH`. The archive and the restore both need it.
- Before step 2, copy any older archive you want to keep outside
  `~/Archives/repoprompt-ce/local/`. After verification, the script keeps the archive
  it just wrote and the newest other completed archive by build number, with the
  marketing version breaking ties.
- The signing registry already records the Apple Development team the build will use.
  Preparation refuses a first install, a move from self-signed signing, and a rotation. A
  first install has nothing to archive: use the
  [one-run install](#install-a-local-production-build). For a move from self-signed
  signing or a rotation, skip steps 1 and 3: quit and archive as step 2 describes, without
  its prepared-bundle check, then run the one-run install with production still quit.

1. Build, sign, and verify the candidate from the `main` checkout while production is still
   running:

   ```bash
   make dev-prepare-local-production
   ```

   `make prepare-local-production` runs the same step without the developer daemon.
   Preparation installs nothing and doesn't write the signing registry. It saves the signed
   bundle at `.build/local-production/RepoPrompt.app`, and it fails before finishing when
   the bundle fails the same checks step 3 lists, for example provenance that doesn't
   record the checkout's `HEAD` with `dirty: false`, or a version that differs from
   `version.env`. If it fails, production keeps running. Fix the cause and prepare again.
   Don't commit, check out, edit tracked files, or run `make clean` in the checkout until
   step 3 finishes.

2. Confirm that the prepared bundle's provenance still records the checkout's commit:

   ```bash
   [[ "$(plutil -extract commit raw .build/local-production/RepoPrompt.app/Contents/Resources/RepoPromptProvenance.json)" == "$(git rev-parse HEAD)" ]] && echo "prepared bundle matches HEAD" || echo "MISMATCH: prepare again before you quit production"
   ```

   Quit the debug app and production only after it prints the match line, then archive the
   current install:

   ```bash
   ./Scripts/local_release_archive.sh local/v1.4.0-b37
   ```

   Then compare the archived and candidate working-journal schema versions before
   replacing the app. The archived build's supported version is
   `working_journal_schema_version` in the new archive's `manifest.json`. The archive
   determines it automatically in this order:

   - `from_bundle`: read `RepoPromptWorkingJournalSchemaVersion` from the archived app's
     `Contents/Info.plist`.
   - `from_commit`: when that key is absent and provenance says `dirty: false` with
     `git_status: "ok"`, read the version with
     `git show <commit>:Sources/RepoPromptDomainRuntime/DomainPersistence.swift`.
   - `unknown`: when neither source yields a version, treat the result as a version difference
     and require the rollback notes below.

   `provenance_commit_working_journal_schema_version` records the clean commit-derived value.
   This value selects the archived version when the bundle key is absent. When the key is
   present, the field is an audit value. Pre-key bundles packaged before the `git_status`
   provenance field resolve as `unknown` and require the rollback notes below. The
   candidate build's supported version is `DomainWorkingJournal.schemaVersion` in
   [`Sources/RepoPromptDomainRuntime/DomainPersistence.swift`](../Sources/RepoPromptDomainRuntime/DomainPersistence.swift).

   Working journals don't identify the app build that wrote them, so they never select the
   archived build's schema version. `observed_working_journal_versions` lists the distinct
   versions found in the shared Application Support snapshot. The candidate's schema version
   must be greater than or equal to the highest observed version. A higher observed version
   blocks promotion. Rollback notes don't make that candidate safe to launch. Quit
   RepoPrompt CE and move the journal files to a backup directory using the path in the
   rollback template below.
   Relaunch the currently installed build, then quit it after it writes fresh journals.
   Re-run the archive command in this step with `LOCAL_RELEASE_ARCHIVE_OVERWRITE=1`.
   Continue only when the replacement archive contains no observed version higher than the
   candidate.

   If the archived and candidate schema versions differ, promotion is blocked until
   the release notes include usable rollback instructions. Start with this template and
   replace the placeholders with the release's exact paths or conversion procedure:

   > **Working-journal rollback (`<candidate>` to `<archived>`):** Quit RepoPrompt CE and
   > restore the archived build without launching it. Move
   > `~/Library/Application Support/RepoPrompt CE/DomainRuntime/v1/*/working-journals/*.json`
   > to `<backup directory outside Application Support>`, or convert those files with
   > `<tested conversion procedure>`. Relaunch the archived build; affected workspaces load
   > from their saved workspace documents and write fresh journals.

3. Install the prepared build:

   ```bash
   CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make install-prepared-local-production
   ```

   This copies the prepared bundle into place without compiling, packaging, or signing. It
   runs as plain `make`, not through the developer daemon, so it never waits behind other
   jobs while production is down. Before replacing anything it checks the copy: the
   signature and designated requirement, the signing team and Keychain service against the
   registry, provenance naming the checkout's `HEAD` with `dirty: false` and
   `git_status: "ok"`, and the version and build against `version.env`. If it refuses,
   nothing was installed. Fix the cause the refusal names first. Either relaunch the
   installed build, prepare again, and repeat step 2 with
   `LOCAL_RELEASE_ARCHIVE_OVERWRITE=1`, or, with production still quit, run the one-run
   install, `CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make install-local-production`, which
   compiles while production is stopped.

4. Launch production and run the [acceptance matrix](#acceptance-matrix) from Claude Code
   and Codex, with both client arms running together and the quit arm last. Confirm the
   bundle provenance names the promoted commit:

   ```bash
   cat "/Applications/RepoPrompt CE.app/Contents/Resources/RepoPromptProvenance.json"
   ```

5. On pass, with `main` pushed at the promoted commit, tag the build and publish the
   receipt. The push preflight checks branches, not tags, and refuses a detached `HEAD`, so
   before pushing the tag, run the commit preflight from the main checkout for the guardrails
   and the remote allowlist, and confirm the promoted commit is on `origin/main`:

   ```bash
   .agents/skills/rpce-contribution-check/scripts/preflight.sh commit
   git merge-base --is-ancestor <promoted commit> origin/main
   git tag -a local/v1.4.0-b38 -m "Local promotion: build 38" <promoted commit>
   git push origin local/v1.4.0-b38
   gh release create local/v1.4.0-b38 \
     --repo mplibunao/repoprompt-ce-local \
     --verify-tag \
     --title "RepoPrompt CE 1.4.0 build 38 (local)" \
     --notes-file <receipt>
   ```

   The receipt records the promoted commit, the build number, the acceptance results, and
   the archive path. On fail, restore from the archive and keep the failed build's archive
   for diagnosis.

   After the tag is pushed, delete the candidate branches the landings left as evidence, up
   to the candidate the promoted commit landed from, including their `-m<i>` bisect
   branches. Leave any later candidate: it may still be open. Candidate branches of an earlier
   version are deleted by hand.

   ```bash
   git fetch --prune origin
   landed="$(git branch -r --points-at <promoted commit> --list 'origin/release/*' | sed -n 's/.*-rc\([0-9]*\)$/\1/p')"
   git ls-remote --heads origin 'release/<version>-rc*' | cut -f2 | sed 's#refs/heads/##' \
     | awk -v n="$landed" '{ m = $0; sub(/.*-rc/, "", m); sub(/-m[0-9]+$/, "", m); if (m + 0 <= n + 0) print }' \
     | while read -r branch; do git push origin --delete "$branch"; done
   ```

## Install a local production build

These commands build and install in one run, with production quit throughout. A promotion
normally splits the run so the build happens while production is still running. The
[promotion procedure](#promotion-procedure) gives those commands. The command-line paths
are the coordinated alias and its direct fallback:

```bash
CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make dev-install-local-production
CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make install-local-production
```

Double-clicking
[`Install RepoPrompt CE Local Production.command`](../Install%20RepoPrompt%20CE%20Local%20Production.command)
in Finder does the same thing. The Finder launcher requires Python 3, confirms replacement
of any existing installed app, runs the coordinated developer daemon, and keeps the
terminal window open so build results stay visible.

Local production packaging requires a full Xcode installation. The installer preserves an
explicit compatible `DEVELOPER_DIR`; otherwise it uses the selected full Xcode or discovers
a compatible Xcode app for that process without changing the system-wide `xcode-select`
setting. The one-run install confirms that the installed app isn't running before any
signing or packaging work, again before staging the new bundle, and again before
replacing the installed app. The prepared install makes the last two checks; preparation
makes none, because it installs nothing and doesn't write the signing registry. These
checks match only the installed app's executable, so a running debug app does not block
installation.

The installer signs the app with an Apple Development certificate from the login keychain.
A free Personal Team certificate works; create one in Xcode under Settings > Accounts >
Manage Certificates. The app's designated requirement anchors on Apple's certificate
authority and the certificate's Team ID, so every build keeps the same code identity,
including builds signed after the certificate is renewed. macOS also ties the app's
Keychain items to the Team ID, so a newly installed build reads the secrets that earlier
builds stored without asking. Once the first team-signed build has been approved, as
described below for a self-signed install, installing and launching a new build needs
nobody at the keyboard to answer a Keychain prompt.

The installer selects the identity by Team ID. On first use it registers the only team
with a valid Apple Development identity and refuses to choose between several teams.
The Finder launcher cannot pass a team, so when several teams have identities, run the
first install from the command line and select one explicitly:

```bash
LOCAL_SIGNING_TEAM_ID=<team> \
  CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make dev-install-local-production
```

When the registered team has several valid identities, as after a renewal, the installer
signs with the one that expires last. When the registered team has none, the installer
stops; it never adopts another team on its own.

The versioned registry is stored at
`~/Library/Application Support/RepoPrompt CE/local-signing-identity-v1.json` with
owner-only directory and file permissions. It records the Team ID and the Keychain service
the app keeps its secrets in. Packaging embeds both in signed bundle metadata, checks the
signed app's Team ID and designated requirement, and prints both before replacing the
installed app. At launch the app uses that Keychain service only when its bundle metadata,
the registry, and its own signature agree; otherwise it keeps secrets in memory for that
launch.

A registry written by a self-signed install moves to team signing on the next install.
The installer registers the selected team and keeps the Keychain service the self-signed
builds used, so stored secrets stay in place. On the first launch of the first
team-signed build, macOS asks once for each stored secret; choose Always Allow. Later
builds read the secrets without asking.

Rotation is deliberately explicit. To move to another team:

```bash
ROTATE_LOCAL_SIGNING_IDENTITY=1 LOCAL_SIGNING_TEAM_ID=<team> \
  CONFIRM_LOCAL_PRODUCTION_INSTALL=1 make dev-install-local-production
```

Rotation registers a new Keychain service named by the team and a high-entropy generation,
so deleting and recreating the registry cannot predictably reconnect to an old service.
Secrets in the prior service are not copied and are inaccessible to the newly signed app;
the prior service remains available for rollback or manual re-entry. If app replacement or
the atomic registry update fails, the installer restores the prior app and leaves the prior
registry authoritative.

The resulting app is host-native and not notarized. Do not upload it to a GitHub Release
and do not copy it to another Mac.

## Rollback unit

One archive covers everything a promotion can break: the installed app bundle, the app's
Application Support state, its preferences domain, and the local signing identity record.
Both scripts refuse to run while any RepoPrompt process holds that state, so quit
production, the debug app, and any attached CLI first. [Live debug app identity and
lifecycle](testing.md#live-debug-app-identity-and-lifecycle) says how the scripts recognize
the debug app.

```bash
./Scripts/local_release_archive.sh local/v1.4.0-b37
./Scripts/local_release_restore.sh local/v1.4.0-b37
```

The archive lands in `~/Archives/repoprompt-ce/<tag>/` and holds `app.zip`,
`application-support.tar.zst`, `defaults.plist`, `local-signing-identity-v1.json` when the
record exists, a `.sha256` sidecar per file, and `manifest.json`. The state tarball is
compressed with `zstd -T0 -3`, which uses every core and keeps the archive step short while
production is stopped. Older archives hold `application-support.tar.gz` instead. Restore
and the seed script read both formats and use the state file that the manifest's `files`
object lists. Archiving and restoring a zstd archive need `zstd` on `PATH`, and both
scripts check for it before they change anything. Restore with the scripts from the
current checkout: older copies of the scripts refuse a zstd archive without changing
anything. The manifest is written
last, so its absence marks an incomplete archive and the restore refuses one. It records the
tag, timestamps, bundle identifier, version, build, signing mode, and the commit read from
the bundle's provenance file. The archive records `working_journal_schema_version` with
status `from_bundle` when `RepoPromptWorkingJournalSchemaVersion` is present in the app's
Info.plist. For older bundles without that key, provenance with `dirty: false` and
`git_status: "ok"` selects the version from the archived commit and records `from_commit`.
Without either source, the archive records a null
version with status `unknown`. `provenance_commit_working_journal_schema_version` records the
clean commit-derived value whether it selects the version or audits the bundle key. Working
journals carry no writer identity and never select the archived version. The archive scans the
live Application Support state for the forward compatibility gate, even when exclusions omit
`DomainRuntime` from the state tarball. The results appear in
`observed_working_journal_versions`. Journals that can't supply
an integer version appear by archive-relative path in `unreadable_working_journals` without
blocking the archive. An empty list in either field means it found none. Re-archiving over a
completed archive needs
`LOCAL_RELEASE_ARCHIVE_OVERWRITE=1`.

`LOCAL_RELEASE_ARCHIVE_EXCLUDES` is a colon-separated list of top-level exclusion rules
and defaults to `DebugApps:Rollbacks:Conductor:DebugApps-*`. An entry ending in `*` matches
top-level names by prefix; every other entry matches an exact name, while matching names
below the top level remain archived. The manifest records the effective list in
`applicationSupport.excludedNames`, which restore honors when it moves excluded entries
back from the rescue copy; `Codex/` stays archived because it holds agent session history.

The debug profile, `~/Library/Application Support/RepoPrompt CE Debug`, sits beside the
production profile rather than inside it, so it is not part of the rollback unit: archive
and restore neither include nor move it. Data that debug builds wrote into the shared profile
before the split, including `Codex/Debug/`, stays in the production profile and is archived
and restored with it. Rolling the debug app back to a build from before the split is unsafe;
[Debug profile isolation](testing.md#debug-profile-isolation) explains why.

`Scripts/seed_debug_profile.py` also reads these archives, without changing them, to copy
production-scale workspaces and history into the debug profile. [Seed the debug profile from
a release archive](testing.md#seed-the-debug-profile-from-a-release-archive) describes it.

The restore verifies every checksum before touching anything, moves the current app and
state into a rescue directory beside the archive, extracts the archived bundle and state,
moves the excluded top-level entries back from the rescue copy, clears the preferences
domain and imports the archived one, and restores the signing identity record. It prints the
rescue directory path; remove it once the restore is confirmed good.

Rehearse the restore against the current install before the first promotion, and again
after any change to the archive format or to how restore extracts the archive. Time each
rehearsal. A rehearsal that takes more than ten minutes means the unit needs work before it
is trusted as a rollback path. Stopping production for a rehearsal needs approval
(`AGENTS.md`, "Commit preflight").

## Build provenance

Packaging writes `Contents/Resources/RepoPromptProvenance.json` into every debug and release
bundle. The manifest records the repository root, worktree path and name, branch, commit,
and build time. `dirty` reports staged or modified tracked files. `untracked_files` reports
non-ignored files outside Git tracking. `git_status` is `ok` when Git supplied both values.
When Git status fails or times out, `git_status` is `unavailable`, and both dirtiness fields
are null. `Scripts/conductor.py` reads the manifest to identify a bundle, and the archive
manifest reads the commit from it. After an install, confirm the file names the promoted
commit with `dirty: false` and `git_status: "ok"`. The `untracked_files` field may be true when
the checkout contains local investigation files.

Debug and release bundles share the `RepoPrompt.app` directory name but declare different
executables in `CFBundleExecutable`; [Live debug app identity and
lifecycle](testing.md#live-debug-app-identity-and-lifecycle) describes both.

## Acceptance matrix

Run this against the launched production app from Claude Code and from Codex, with both
client arms running together. Running it "from" a client means issuing at least one of
these calls as a RepoPrompt MCP tool call inside that client's own session: raw CLI output
cannot prove client-side selector and routing behavior.

`$CLI` is the user-space CLI link the app maintains for the release build
(`MCPFilesystemIdentity.userSpaceCLIURL()`), which resolves to the installed bundle's
`repoprompt-mcp`:

```bash
CLI="$HOME/RepoPrompt/repoprompt_ce_cli"
```

`~/Library/Application Support/RepoPrompt CE/repoprompt_ce_cli` is a legacy link to the
same executable; prefer the path above.

A release candidate runs this matrix against the debug app instead, as described in
"Landing" in [`CONTRIBUTING.md`](../CONTRIBUTING.md): set `CLI=rpce-cli-debug` and read
"production" in this section as the debug app. Run the client arms as Claude Code and Codex
sessions started with `rpce-cli-debug … agent_run`, each making at least one matrix call as
a RepoPrompt tool call, whether the agent running the checklist is in RepoPrompt Agent Mode,
Claude Code, or Codex.

Production runs both client arms the same way, started together. Start a Claude Code
session and a Codex session, each with `"$CLI" -w "$W1" -t "$T1" -c agent_run` naming that
arm's own `$T1`, one with a `claudeCode` model and one with a `codexExec` model, and tell
each to make the `$W1` selection, roots, Context Builder, and Oracle rows through its own
RepoPrompt tools. Start the second without waiting for the first. Without `-t`, a session
starts from the window's active tab instead of its background tab. While they work, the
operator runs the agent starts, the steer, and the worktree run with `$CLI`. The operator
also runs the `$W2` lines: set the `$W2` selection before you start the client arms and
read it back after both finish, so the read-back shows whether either arm's selection
reached `$W2`. Run `list_sessions` last, once both client sessions and the operator's
agents are terminal. Each client session's transcript from
`"$CLI" -w "$W1" -c agent_manage -j '{"op":"get_log","session_id":"<id>"}'` lists each of
its calls as a `tool_call` entry, which is the evidence the receipt cites.

Run against what production already has open; don't create workspaces, windows, or
worktrees for acceptance. `$W1` is a window ID from the `windows` row in the block below.
`$FILE` is a file in that window's workspace, and `$WT` is the path of any existing linked
worktree of it. Each client arm selects in its own background compose tab, so no tab in
use changes and the two arms never share a selection:
`"$CLI" -w "$W1" -c manage_workspaces -j '{"action":"create_tab","name":"acceptance"}'`
creates one, and that arm's `$T1` is the `context_id` in its reply, which is also the tab's
ID. Create one per client arm. The two `$W2` lines run only when a second window is already
open; otherwise the receipt records them as not run. When they run, create one `$T2` the
same way with `-w "$W2"`. The operator uses it for the whole run. After the arms, close
each tab in its own window with `{"action":"close_tab","tab":"<tab ID>"}`. Close them by
ID rather than name, because Context Builder renames the tab it runs in.

The Codex and Claude Code arms use `codexExec:gpt-6-luna-low` and
`claudeCode:haiku:low`. Update these when a provider retires a model. If
Claude Code rejects its ID as an unknown `model_id`, or Codex reports that the
model doesn't exist, look up a current one:

1. In **Settings → Agent Models**, turn off **Hide non-role models from MCP
   agents**. While it is on, `list_agents` returns only role labels.
2. Run
   `"$CLI" -w "$W1" -c agent_manage -j '{"op":"list_agents","roles_only":false}'`
   and copy an identifier from `agents[].models[].model_id`. Expand a Codex
   brace pattern such as `codexExec:gpt-6-luna-{low|medium|high}` to one
   alternative, and avoid `-fast` identifiers.
3. Turn the setting back on. A typed-in identifier keeps working while it is on.

Every row must pass, the client arms making their own rows and the operator the rest, as
described above:

```bash
"$CLI" -e 'windows'                                                              # window IDs
"$CLI" -w "$W2" -t "$T2" -c manage_selection -j '{"op":"set","paths":["<another file>"]}'  # run before the client arms start
"$CLI" -w "$W1" -t "$T1" -c manage_selection -j '{"op":"set","paths":["'"$FILE"'"]}'
"$CLI" -w "$W1" -t "$T1" -c manage_selection -j '{"op":"get","view":"files"}'     # $FILE only
"$CLI" -w "$W1" -t "$T1" -c context_builder -j '{"instructions":"Reply with the selected file and its root.","response_type":"question"}' # names $FILE, never the $W2 file
"$CLI" -w "$W1" -t "$T1" -c oracle_send -j '{"message":"Reply ORACLE_OK and identify the selected root."}' # terminal ORACLE_OK, reusable chat_id
"$CLI" -w "$W1" -c agent_run -j '{"op":"start","model_id":"codexExec:gpt-6-luna-low","message":"Reply CODEX_OK.","detach":true}'
"$CLI" -w "$W1" -c agent_run -j '{"op":"wait","session_id":"<codex session>","timeout":180}' # terminal state carrying CODEX_OK
"$CLI" -w "$W1" -c agent_run -j '{"op":"start","model_id":"claudeCode:haiku:low","message":"Wait for steering.","detach":true}' # returns session_id
"$CLI" -w "$W1" -c agent_run -j '{"op":"steer","session_id":"<claude session>","message":"Reply CLAUDE_STEER_OK."}'
"$CLI" -w "$W1" -c agent_run -j '{"op":"wait","session_id":"<claude session>","timeout":180}' # terminal state carrying CLAUDE_STEER_OK
"$CLI" -w "$W1" -c agent_run -j '{"op":"start","model_id":"explore","worktree":"'"$WT"'","message":"Report pwd and branch.","detach":true}'
"$CLI" -w "$W1" -c agent_run -j '{"op":"wait","session_id":"<explore session>","timeout":180}' # reports $WT, not the main checkout
"$CLI" -w "$W2" -t "$T2" -c manage_selection -j '{"op":"get","view":"files"}'     # only the $W2 file; run after both client arms finish
"$CLI" -w "$W1" -c agent_manage -j '{"op":"list_sessions"}'                      # child binding and provenance exact, no orphan active run
```

If the Codex wait ends with the provider refusing the model or a usage-limit
message, that is an account problem only when the refused model is the chosen
identifier without its effort suffix (`gpt-6-luna` for
`codexExec:gpt-6-luna-low`) or the message is a usage limit. Then choose
another Codex identifier or retry later. It is never a pass. A refusal naming
any other model is a RepoPrompt failure to investigate.

One arm stays outside the script: quit production and relaunch it, then confirm the
long-running agent processes and their MCP descendants are gone and a new run starts. Before
the quit, start a Codex agent that calls `get_file_tree` with type `roots` and then runs
`sleep 300` through its shell. Once the `sleep` process exists, record the production app's
process ID and every descendant. After the quit, every recorded process must be gone. After the
relaunch, a fresh Codex session's roots query must complete. There,
`agent_manage` `list_sessions` shows the sleeping agent's session as `cancelled`, its handle has
expired and it has no processes. If the session still shows `running`, the arm has failed. Run
this arm last. MP's go for the promotion covers this quit when production is idle apart from this
arm's own sleeping agent (`AGENTS.md`, "Commit preflight"); a release
candidate quits the debug app, which needs no approval.

## KeyboardShortcuts resource lookup workaround

Packaging copies the SwiftPM resource bundle to
`RepoPrompt.app/Contents/Resources/KeyboardShortcuts_KeyboardShortcuts.bundle`, which is not
where `Bundle.module` looks. [`Scripts/package_app.sh`](../Scripts/package_app.sh) therefore
patches the pinned `KeyboardShortcuts` checkout before compilation so the package finds its
localized resources there first, and validates the packaged layout afterwards; the universal
builder applies the same patch to each architecture's isolated checkout.

The patch, the bundle copy, and the layout validator have to stay in sync. Do not remove the
workaround without confirming that **Settings → Keyboard Shortcuts** opens in a packaged app
build. A cleaner fix would make the adjusted source part of normal dependency resolution, by
upstreaming the resource lookup fix, depending on a pinned fork, or vendoring a local patched
package.

## Bundled Codex artifact

Debug and release packaging include the complete official OpenAI Codex 0.177.3 standalone
package. The authority is the repository-owned
[`Vendor/Codex/manifest.json`](../Vendor/Codex/manifest.json), which pins the official
[`rust-v0.177.3` release](https://github.com/openai/codex/releases/tag/rust-v0.177.3), the
official [`codex-package_SHA256SUMS`](https://github.com/openai/codex/releases/download/rust-v0.177.3/codex-package_SHA256SUMS),
both macOS package assets, their complete extracted layouts, file hashes, architectures, and
primary executable signing identities. The upstream release publishes SHA-256 sums but does
not document a public GPG, minisign, or SLSA verification procedure, so acquisition requires
both the fixed HTTPS release URLs and agreement between the official checksum file and the
independently pinned repository manifest.

Packaging is the only automatic acquisition boundary; the app never downloads Codex at
runtime. To acquire or inspect the cache explicitly:

```bash
make codex-acquire                         # verifies both macOS packages
make codex-acquire CODEX_ARCH=host         # current host only
make codex-status                          # offline verification of both caches
```

The verified cache lives under `.build/codex-runtime/<manifest-version>/<target>/` by default
and can be relocated with `REPOPROMPT_CODEX_CACHE_ROOT`. Ordinary host-native debug and
non-public packaging defaults to the host target and embeds one package under that target
name. Setting `REPOPROMPT_CODEX_ARCH=all` explicitly for one of those host-native lanes embeds
both target packages. Universal release-candidate lanes always select `all`, acquire and embed
both official macOS packages, and reject an explicit single-target selection.

Each intact thin package is copied to the stable target-specific layout
`Contents/Resources/BundledRuntimes/Codex/<target>/`. Ordinary host-native output contains only
its selected target directory, while explicit `REPOPROMPT_CODEX_ARCH=all` output and universal
artifacts contain both `aarch64-apple-darwin/` and `x86_64-apple-darwin/`. Runtime selection
fails closed unless the package matching the running app architecture is present. Each target
subtree preserves `codex-package.json`, `bin/codex`, `bin/codex-code-mode-host`,
`bin/codex-exec-server`, `codex-resources/`, `codex-path/`, and all additional package
resources; the binaries inside remain thin and must match the directory's target
architecture. Each package also carries a native voice runtime under
`codex-resources/voice/`. Its `bin/codex-voice-host` executable and
its libraries and plugins are manifest-owned Mach-Os like the rest of the package, and their
third-party components are listed in [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md).

The two signing paths treat this subtree differently. Debug and local production packaging
through `Scripts/package_app.sh` does **not** thin, mutate, or re-sign anything in it: the
outer app signature seals the resource tree, and the exact-byte pin preserves the upstream
signatures. The artifact verifier then rechecks every byte and architecture, plus the OpenAI
signing identity and entitlements pinned for the three primary executables: V8 for `bin/codex`
and `bin/codex-code-mode-host`, and none for `bin/codex-exec-server`. This mixed-authority
layout passes macOS strict deep code signature verification without changing the upstream
binary hashes. The voice host's shipped entitlements are not part of
that vendor-preserved contract, and the outer app gains no microphone entitlement from
carrying the voice runtime. The parked Developer ID path in
`Scripts/sign_staged_release.sh` instead re-signs every manifest-owned Mach-O at its final
bundle path from the manifest's closed-world entitlement profile: V8 JIT only for `bin/codex`
and `bin/codex-code-mode-host`, audio input only for the voice host, and no entitlements for
the remaining Mach-Os. It reads those grants from the repository-owned
`AppBundle/CodexV8JIT.entitlements` and `AppBundle/CodexAudioInput.entitlements` plists rather
than preserving vendor metadata, then verifies the exact payloads, architectures, RepoPrompt
signing team, and per-path entitlements.

The bundled package is RepoPrompt's default Codex runtime authority; runtime selection never
falls through to the user's shell `PATH`. Advanced users may set one explicit absolute external
override with `REPOPROMPT_CODEX_EXECUTABLE`. RepoPrompt rejects overrides older than 0.149.0,
the external admission minimum, which stays deliberately below the exact bundled and
schema-gate pin at 0.177.3 because no outgoing request needs the newer version.
[`docs/architecture/codex-app-server-schema-gate.md`](architecture/codex-app-server-schema-gate.md)
owns the per-rotation schema findings behind both numbers and the limits of what admission at
the floor proves. An admitted override can still be too old for a model: OpenAI
[asks for Codex 0.177.1 or later](https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex)
to use GPT-6.3 Astra with ChatGPT sign-in. Bundled and external runtimes both use RepoPrompt-owned
`CODEX_HOME` and `CODEX_SQLITE_HOME` directories in the build flavor's profile,
`~/Library/Application Support/RepoPrompt CE/Codex/Release/` for release and
`~/Library/Application Support/RepoPrompt CE Debug/Codex/Debug/` for debug, leaving
`~/.codex` and official Codex App state unmodified. On each launch RepoPrompt reads three global
files from `~/.codex` (`AGENTS.override.md`, `AGENTS.md`, and `hooks.json`) into the
RepoPrompt-owned `CODEX_HOME` and never writes to `~/.codex`. Codex stores hook trust in that
home's `config.toml`, separate from `~/.codex`, so approving a global hook enables it for every
Codex session in that build profile. Edit global hooks in `~/.codex/hooks.json`, never in the copy
in the RepoPrompt-owned home, because a copy edited to match neither the last copied version nor
`~/.codex/hooks.json` fails every Codex launch. Hook commands run
with the RepoPrompt-owned `CODEX_HOME`, so a path under `$CODEX_HOME` doesn't resolve to
`~/.codex`.
[The ADR](adr/2026-11-18-codex-global-hooks-in-isolated-home.md) records the decision.

Within that isolated `config.toml`, RepoPrompt owns the `[mcp_servers.RepoPromptCE]`
launch/policy keys, the managed global tool-output limit, and exactly
`[features.code_mode].enabled` plus `[features.code_mode].direct_only_tool_namespaces`. It
preserves other TOML, applies repeated updates idempotently, and stops with an actionable
conflict instead of guessing when the code-mode policy is ambiguous, uses dotted or inline
definitions that would redefine the owned table/keys, or uses `non_prefixed_mcp_tool_names`.

The 0.177.3 packages contain a standalone `bin/codex-exec-server` executable, which
`codex-package.json` names in its `execServer` field. RepoPrompt still launches only
`bin/codex`, but runtime selection refuses a bundled package whose helper is missing or not
executable. The packages contain no bundled Zsh: as the
[Codex 0.163.0 release notes](https://github.com/openai/codex/releases/tag/rust-v0.163.0) say,
Codex stopped bundling its patched Zsh and runs shell commands through its standard shell
executor. The voice runtime's packaged notice, source manifest,
and licences are copied as the `VOICE-*` files in
[`ThirdPartyLicenses/codex/`](../ThirdPartyLicenses/codex/) and are covered by the packaged
legal inventory checksum contract.

To diagnose acquisition independently of a build, run:

```bash
python3 Scripts/codex_runtime_artifact.py acquire --arch all
python3 Scripts/codex_runtime_artifact.py verify \
  --arch aarch64-apple-darwin \
  --package .build/codex-runtime/0.177.3/aarch64-apple-darwin
python3 Scripts/codex_runtime_artifact.py stage-bundle \
  --arch all \
  --cache-root .build/codex-runtime \
  --bundle /tmp/RepoPrompt-Codex-bundle
python3 Scripts/codex_runtime_artifact.py verify-bundle \
  --arch all \
  --bundle /tmp/RepoPrompt-Codex-bundle
```

Rotate the pin only by reviewing a new official release and its checksum asset, updating every
archive and exact-tree hash in the manifest, capturing the new license/notice files, and
rerunning the offline artifact tests plus a promoted build's acceptance matrix. Never derive a
new pin from an unverified local installation.

### Guarded Codex update candidates

`Scripts/codex_update_candidate.py` prepares evidence for a possible rotation; it does not edit
or replace `Vendor/Codex/manifest.json`. Select exactly one explicit stable version/tag newer
than the current pin, or opt in explicitly to GitHub's latest stable release. Replace `X.Y.Z`
with the published stable version:

```bash
make codex-update-candidate CODEX_CANDIDATE_VERSION=X.Y.Z
make codex-update-candidate CODEX_CANDIDATE_TAG=rust-vX.Y.Z
make codex-update-candidate CODEX_CANDIDATE_LATEST=1
```

Official mode accepts no baseline or verification-tool override: it uses the repository
manifest, `/usr/bin/lipo`, `/usr/bin/codesign`, and live official `openai/codex`
metadata/assets. `--release-json`, `--asset-dir`, or any non-default baseline/tool requires
`--fixture-mode`; that mode rejects `--latest-stable` and marks the report, manifest filename,
metadata, marker file, and provenance as a **NON-PROMOTABLE TEST FIXTURE**. Fixture provenance
records the baseline path and digest, explicit selection mode, input sources, and effective
tools so fixture evidence cannot make an official-online claim.

The tool rejects draft and prerelease releases, requires exactly one checksum asset and both
exact macOS package assets, bounds downloads to the release-declared size, bounds archive
members and total expansion, and verifies the archives against the upstream checksums. It then
uses the same artifact verifier as packaging to reject extracted-layout, Mach-O
inventory/architecture, normalized-payload, and OpenAI signing-identity drift. The official
output directory contains a proposed `candidate-manifest.json`, `candidate-provenance.json`,
sanitized `release-metadata.json`, the upstream checksum file, self-checksums, and a
deterministic `candidate-report.md`. The live 0.177.3 pin remains authoritative until a
complete rotation change is reviewed and deliberately applied.

The tool has no way to accept layout drift, and it refuses a candidate that isn't newer than
the pinned version. When a new release removes package entries, review the removal, delete
those tree entries from `Vendor/Codex/manifest.json` while its `version` is still the current
pin, along with the `machOFiles` and `releaseSigningEntitlements` entries of any removed Mach-O,
and then run the official candidate against that manifest.

When a new release adds package entries, review each addition, then add it to the manifest
while its `version` is still the current pin. Each added path gets a tree entry with its
expected kind and executable bit; the candidate run fails if either is wrong. A file's
`sha256`, and a Mach-O's `normalizedSha256`, take an all-zero placeholder, because the pinned
packages have no such file. An added Mach-O also gets a `machOFiles` entry and its reviewed
`releaseSigningEntitlements` profile. An added primary executable, one that
`codex-package.json` names, also gets `requiredLayout` and `signedExecutables` entries.
`Scripts/codex_runtime_artifact.py` fixes the required layout, the set of primary signature
policies, and the expected `codex-package.json` metadata, so change those in the same working
tree and leave its `SUPPORTED_VERSION` at the current pin. `Scripts/codex_vendor_guardrails.sh`
pins the same primary signature policies, and `CodexRuntimeAuthority.swift` checks the package
metadata and each primary executable before launch, so an added primary executable changes both
too. The official candidate then checks each declared primary signing identity and entitlement
profile against the release, and its report lists the placeholder entries among the changed
payloads. Replace the manifest with the reviewed `candidate-manifest.json`, then move
`SUPPORTED_VERSION` and the other pins to the new version. The 0.170.0 rotation added
`bin/codex-exec-server` this way.

The known-good production rollback for the 0.177.3 rotation is Codex 0.170.0
(`rust-v0.170.0`; manifest SHA-256
`82a2ee4d43e4695af909c2bb64b84d4f7c6f7823b9f058f0a0619da959c2cd08`, arm64 package archive
SHA-256 `975524bf13aedd1b122d8d0e00c09ee67091b8f688c0b374943dbb3cf22c7893`, x86_64 package
archive SHA-256 `2e971524460a570b913dbdc9b49e5e9c14556e44e7f62f00b95b4a8f1e2cdf25`), the
runtime in production build 75. The older verified fallback is Codex 0.159.0
(`rust-v0.159.0`; manifest SHA-256
`e4f0751ca1be87f05920b76fd867d349759dc468e4e4e2f0db8e321be8197246`, arm64 package archive
SHA-256 `7748d07d7921a67b91d015e9d0f43177c675977e67f955b2f8fb96dc880dd5d7`, x86_64 package
archive SHA-256 `ab64d30288454124c7c15abd81672a9dfda7e3e723d76c4cfa6c0aba4b439017`). Roll back by
reverting each complete rotation change made since the target runtime and rebuilding from the
restored manifest, rather than mixing old and new authority files. Returning to 0.159.0 means
reverting the 0.177.3, 0.170.0, and 0.164.0 rotations. A source revert doesn't undo saved
model selections that only the newer runtime advertises, such as `gpt-6.3-astra-persistent`,
or any state the newer runtime wrote under the RepoPrompt-owned Codex home; restore those from
the [rollback unit](#rollback-unit) archive when needed.

The manual **Codex Runtime Update Candidate** workflow runs only from `main`, has
`contents: read`, uploads those evidence files, and cannot commit, open a pull request, or
publish a release. Local and workflow runs share the same repository-owned tool. A report is
not approval: it leaves the external override floor as an explicit policy decision and requires
review against
[`docs/architecture/codex-app-server-schema-gate.md`](architecture/codex-app-server-schema-gate.md),
license/NOTICE review, focused validation, rollback confirmation, and soak before any rotation.

## Public release train

The Developer ID, notarization, Sparkle feed, and GitHub Release publishing lane is parked
under `Scripts/parked-upstream-release/` and `.github/workflows-parked/`; each directory's
README states what a lane needs to run again.
