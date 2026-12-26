# Run ledger: port part of upstream PR 986, keep journal-only edits on launch and on a switch

Request: issue #487 · Plan: `port-986-working-copy-survives-launch-2026-12-26.md`

After a relaunch or a workspace switch, the window read `workspace.json` over edits that had reached only the working journal, and the next save removed them from the journal too. The run ports the part of upstream PR 986 (upstream commit `ce10007e6`) that keeps them, and one line of upstream PR 1363 (upstream commit `8b47b8ad1`) for pinned tabs.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The switch takes a dirty runtime document, and a pin protects only the shown workspace | done | pair (Claude Opus 5.5) | `fix(workspaces): keep journal-only edits on launch and on a switch` |
| 2. Live checks in the debug app | pending | | |

## What is guaranteed

- **One writer.** When one window of one app writes a workspace, an edit to its tabs or prompts that reached only the journal is there after a relaunch and after switching away and back, and the next save writes it to the file. Two rare exceptions: a journal that can't be read, where the runtime serves the file and makes the workspace read-only, and a command without changes that puts an older clean state back into the runtime's memory while a newer edit is being committed. The second behaves as before this change.
- **Several writers.** With two windows, or a headless process beside the app, there is no such guarantee. #490 can put an older document into the journal under a newer dirty revision. A switch then shows that older document, and the next save writes it over the newer file. Before this change the switch read the newer file.
- **Folders.** A folder added or removed only in the journal shows after the launch, but the next save takes the folder list from the file again.

## 1. The switch takes a dirty runtime document, and a pin protects only the shown workspace

- Decision: the switch has two sources, the runtime's document when it has edits the file lacks, and otherwise the file. The window's own unsaved edits are not a source, because a window can't tell its own edit from another window's newer document. Source: design review finding.
- Decision: a clean workspace is still read from the file. Upstream never reads the file while a runtime is connected. Here nothing reloads the editor after the runtime sends a changed document, so upstream's rule would lose a file that another program replaced just before the switch. Source: approved plan.
- Decision: with the runtime's document the switch also takes its revisions and digest. Without them the next save is refused, because it expects an older revision. Upstream takes them on every switch, together with its folder reconciliation. Source: design review finding.
- Decision: an answer that is older than what the window has is ignored, as upstream does. A missing or undecodable answer leads to the file only when the window's own revision is clean. Source: design review finding.
- Decision: a cancelled switch is checked after each wait, before the workspace list changes, as upstream does. Before, a switch cancelled during the file read still replaced the target's model. Source: design review finding.
- Decision: a pin protects a tab only in the workspace the window shows. Without this line, renaming or hiding a workspace that isn't open writes the window's older copy of a pinned tab over the journal's edit. For the workspace being opened the line isn't needed, because the switch puts in the runtime's whole document. Source: approved plan.
- Decision: the copy that the "changed while it was being loaded" check compares is taken after the runtime's answer. Taken before, a projection during the new wait would refuse the switch for no reason. Source: orchestrator judgment.
- Decision: the test fixture for windows on a private runtime is in `Tests/RepoPromptTests/Helpers/DomainRuntimeWindowTestSupport.swift`, because the tests for #524 and #494 need it next. Source: refactor review finding.
- Evidence: each test fails when its line is disabled. Reading the file for a dirty document: the editor shows `first saved` instead of `first journal`, and a tab is missing. Not taking the revisions: the save is refused with a revision conflict. The old pin rule: the renamed file has the old prompt. Without the check for an outdated answer: the editor shows the older text, and a save writes it. Without either cancellation check: the target's model changes.
- Evidence: `testSwitchShowsAFileReplacedWhileTheJournalIsClean` passes before and after the change, and fails with upstream's rule.
- Evidence: the correctness review ended with no blocker and no should-fix. The refactor review's edits made the source about 20 lines and the tests about 50 lines smaller.
- Correction to the plan: a new window reads only those workspaces from their files that an index from an earlier build lists. The pinned-tab problem is therefore less common at launch than the plan says. It also happens in any window that already lists the workspace, and the change covers both.
- Correction to the plan: a save right after the switch is accepted when the newer document came from the journal. When it came from the file, a save can still be refused until the runtime's document arrives in the window, as before.
- Known gap: a switch that didn't save first and is cancelled during one of the two waits leaves the search of the previous workspace unavailable until the next switch or refresh. The two checks just before behave the same way.
- Deferred: the folder list. Keeping a journal-only folder needs a record of the folder list that the journal's edit started from, or upstream's folder reconciliation. No issue yet.
- Deferred: #490, which limits the guarantee to one writer.
