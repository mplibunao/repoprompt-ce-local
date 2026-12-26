# Run ledger: port part of upstream PR 986, keep journal-only edits on launch and on a switch

Request: issue #487 · Plan: `port-986-working-copy-survives-launch-2026-12-26.md`

After a relaunch or a workspace switch, the window read `workspace.json` over edits that had reached only the working journal, and the next save removed them from the journal too. The run ports the part of upstream PR 986 (upstream commit `ce10007e6`) that keeps them, and one line of upstream PR 1363 (upstream commit `8b47b8ad1`) for pinned tabs.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The switch takes a dirty runtime document, and a pin protects only the shown workspace | done | pair (Claude Opus 5.5) | `fix(workspaces): keep journal-only edits on launch and on a switch` |
| 2. Pending edits, a shared tab ID and search during a switch | done | implementation sub-agent | `fix(workspaces): keep pending edits and search when a switch stops`, `fix(workspaces): stop a switch when an edit follows a newer document` |
| 3. Live checks in the debug app | done | live tester | |
| 4. A waiting prompt when another window saves | deferred, known limit | implementation sub-agent | |

## What is guaranteed

- **One writer.** When one window of one app writes a workspace, an edit to its tabs or prompts that reached only the journal is there after a relaunch and after switching away and back, and the next save writes it to the file. Two rare exceptions: a journal that can't be read, where the runtime serves the file and makes the workspace read-only, and a command without changes that puts an older clean state back into the runtime's memory while a newer edit is being committed. The second behaves as before this change.
- **Several writers.** With two windows, or a headless process beside the app, there is no such guarantee. Two saves of one window that overlap count as two writers here. #490 can put an older document into the journal under a newer dirty revision. A switch then shows that older document, and the next save writes it over the newer file. Before this change the switch read the newer file.
- **Folders.** A folder added or removed only in the journal shows after the launch, but the next save takes the folder list from the file again. The workspace then loses the added folder, or gets the removed one back. No folder is deleted on disk.
- **Edits in a workspace that isn't open.** MCP can store a prompt in such a workspace, where it waits in the window's memory. When it arrives while a switch to that workspace waits for the runtime, the switch now stops. When it was already waiting before the switch began, which includes a second try after such a stop, the file or the journal still replaces it, as before. When another window saves that workspace first, its save doesn't have the waiting prompt, as before. This window then takes the other window's version of the tab, and the prompt is gone. In a pinned tab without a loaded chat, build 78 kept the prompt until this window opened the workspace. Section 4 has the steps.

## 1. The switch takes a dirty runtime document, and a pin protects only the shown workspace

- Decision: the switch has two sources, the runtime's document when it has edits the file lacks, and otherwise the file. The window's own unsaved edits are not a source, because a window can't tell its own edit from another window's newer document. Source: design review finding.
- Decision: a clean workspace is still read from the file. Upstream never reads the file while a runtime is connected. Here nothing reloads the editor after the runtime sends a changed document, so upstream's rule would lose a file that another program replaced just before the switch. Source: approved plan.
- Decision: with the runtime's document the switch also takes its revisions and digest. Without them the next save is refused, because it expects an older revision. Upstream takes them on every switch, together with its folder reconciliation. Source: design review finding.
- Decision: an answer that is older than what the window has is ignored, as upstream does. A missing or undecodable answer leads to the file only when the window's own revision is clean. Source: design review finding.
- Decision: for a listed workspace, a cancelled switch is checked after the runtime's answer and after the file was read, before the workspace list changes, as upstream does. Upstream's later checks, after the activation check and for an unlisted workspace, aren't ported. Before, a switch cancelled during the file read still replaced the target's model. Source: design review finding.
- Decision: a pin protects a tab only in the workspace the window shows. Without this line, renaming or hiding a workspace that isn't open writes the window's older copy of a pinned tab over the journal's edit. For the workspace being opened the line isn't needed, because the switch puts in the runtime's whole document. Source: approved plan.
- Decision: the copy that the "changed while it was being loaded" check compares is taken after the runtime's answer. Taken before, a projection during the new wait would refuse the switch for no reason. Source: orchestrator judgment.
- Decision: the test fixture for windows on a private runtime is in `Tests/RepoPromptTests/Helpers/DomainRuntimeWindowTestSupport.swift`, because the tests for #524 and #494 need it next. Source: refactor review finding.
- Evidence: each test fails when its line is disabled. Reading the file for a dirty document: the editor shows `first saved` instead of `first journal`, and a tab is missing. Not taking the revisions: the save is refused with a revision conflict. The old pin rule: the renamed file has the old prompt. Without the check for an outdated answer: the editor shows the older text, and a save writes it. Without either cancellation check: the target's model changes.
- Evidence: `testSwitchShowsAFileReplacedWhileTheJournalIsClean` passes before and after the change, and fails with upstream's rule.
- Evidence: the correctness review ended with no blocker and no should-fix. The refactor review's edits made the source about 20 lines and the tests about 50 lines smaller.
- Correction to the plan: a new window reads only those workspaces from their files that an index from an earlier build lists. The pinned-tab problem is therefore less common at launch than the plan says. It also happens in any window that already lists the workspace, and the change covers both.
- Correction to the plan: a save right after the switch is accepted when the newer document came from the journal. When it came from the file, a save can still be refused until the runtime's document arrives in the window, as before.
- Deferred: the folder list. Keeping a journal-only folder needs a record of the folder list that the journal's edit started from, or upstream's folder reconciliation. #528 has the port.
- Deferred: #490, which limits the guarantee to one writer.

## 2. Pending edits, a shared tab ID and search during a switch

- Decision: the prompt that a restore copies into the workspace's own prompt field comes from the tab in that workspace. Duplicate cleanup leaves hidden recovery copies whose tabs keep their IDs, and the old lookup took the first tab with that ID in any workspace. The two lookups before it are already limited to the open workspace in the code this branch is based on. Source: review finding.
- Decision: a switch stops with "changed while it was being loaded" when the target's model changed in this window during the wait for the runtime, usually by an MCP call or as a change passed on from another window. A projection moves the revisions but not the window's version of the workspace, and the switch still accepts it. A change that follows a projection in the same wait moves both, and the switch stops. It also stops for a projection that kept this window's copy of a tab with a loaded chat, because that moves the version too. A second try then goes through. Source: review finding.
- Decision: when the workspace list reloads, a workspace whose document is unchanged keeps the window's model, as the presentation bridge already does. Before, renaming one workspace in another window replaced every other model too. Source: review finding.
- Decision: the reload still replaces a model whose retirement marker differs from the document's. A cleanup or restore puts the marker into the list before its save ends, and a reload in between then takes the document, as before. `WorkspaceDuplicateCleanupTests` expects the reload to repair a lost marker. Source: orchestrator judgment.
- Decision: a switch that doesn't save keeps the previous workspace's search until its target is active. The other option was to rebuild the search after a cancellation. That would load the previous workspace again from its file and could lose its unsaved edits. A window that restores from the empty Default workspace ends its search at the start, as before, so a search that arrives during the restore waits for the restored workspace. Source: review finding, with the choice between its two options by orchestrator judgment.
- Decision: a switch that fails before it touched the search no longer ends it. This also covers a switch that is refused before it starts. Source: orchestrator judgment.
- Evidence: each test fails without its line. The tab lookup: the workspace's prompt field shows `recovery copy`. The edit during the wait: the switch goes on for a dirty and for a clean answer, and without the version also when the answer's document arrives before the edit. The reload: the pinned tab shows `saved` instead of `pending`, and so does the file after a rename. The search: it is `unavailable` after both cancellations, and during a launch restore it would use the empty Default workspace.
- Known gap: a switch that saves first and is cancelled before it unloads the folders still leaves the previous workspace without search until the next switch, as before this change.

## 3. Live checks in the debug app

The checks ran on December 26, 2026 on a debug build of `4eeae2bf2`, with disposable workspaces and **Restore workspaces on launch** on. The editor, the tabs and the pin were read through the accessibility tree, without screenshots. For checks 1, 1b, 2 and 4 the workspace folder was read-only while the edit was made, so that only the journal got it. In each of them the file's checksum stayed the same until the folder was writable again.

- Evidence, check 1, relaunch: the editor, the second tab and a tab added while the folder was locked had the journal's text after the relaunch. The next save wrote all three and cleared the journal's dirty revision.
- Evidence, check 1b, hidden recovery copy: with a hidden workspace that sorts first and has a tab with the same ID, the editor showed the journal's text, not the copy's. The next save also wrote it to the workspace's own prompt field, and the copy kept its text.
- Evidence, check 2, switch: the journal's text was in the editor after switching away and back, and the next save wrote it.
- Evidence, check 3, replaced file: after the journal was clean, the active tab's prompt was replaced in the file while another workspace was open. The runtime still had the old text just before the switch back, and the editor then showed the replacement. The next save kept it.
- Evidence, check 4, changed pinned tab: the first window committed a prompt to the journal only. The second window, which didn't have the workspace open, then renamed it. The file had the new name, the journal's prompt and the pin.
- Evidence, check 5, waiting prompt in a pinned tab: MCP set a prompt in a workspace that wasn't open in the first window. After the second window renamed an unrelated workspace, the first window still returned that prompt.
- Decision: check 5 ended differently from the plan. The first window was to rename the workspace with the waiting prompt. Renaming needs the Settings window, which would have taken the keyboard, so the second window did it. The file then had the new name, the pin and the older prompt, because the second window never had the waiting one. That is the limit under "Edits in a workspace that isn't open", and section 4 follows from it. Source: orchestrator judgment.
- Evidence, control for check 5: with the windows swapped, the window that had the waiting prompt renamed the workspace, and the tab's saved prompt was the new one. The workspace's own prompt field still had the old text. The app fills that field only when it opens the workspace or saves it while it's open, and reads it only from a file without tabs.
- Not run: check 5 on a build without this change, because renaming needs Settings there too. The edit during a switch and the search after a cancelled switch are too short to stage by hand, and only the tests cover them.

## 4. A waiting prompt when another window saves

In one case this branch keeps less than build 78 did:

1. Open two windows. The workspace P has a pinned tab without a loaded chat, and P isn't open in the first window.
2. Store a prompt in that tab through the first window, with MCP `prompt set`. It waits in that window's memory.
3. Rename P in the second window, or save it there in another way.
4. Read the tab's prompt through the first window.

In both builds the file has the older prompt, because the second window never had the waiting one. Build 78 still returns the waiting prompt in step 4 and writes it when the first window saves P, but drops it when that window opens P. This branch returns the older prompt. The same goes for the rest of the pinned tab. When Context Builder stores a prompt and a file selection in it together, the first window drops both if the other save arrives before Context Builder's own save at the end of its run. A tab without a pin or a loaded chat lost such edits in build 78 too.

- Evidence: a throwaway test ran steps 2 to 4 on this branch and with build 78's pin rule and list reload. With build 78's rules, the first window's older copy of a pinned tab also stayed when P had been saved later, and a rename of P wrote that older prompt to the file.
- Decision: build 78's pin rule doesn't come back. With it, renaming a closed workspace writes the window's older prompt over an edit that only the journal has, which is the loss #487 describes. Two tests of this port then fail, `testRenamingAClosedWorkspaceKeepsAPinnedTabsJournalEdit` and `testRenamingAnotherWorkspaceKeepsAPendingEditInAPinnedTab`. They also fail with build 78's list reload added. Source: orchestrator judgment.
- Decision: the branch doesn't compare prompts to tell which one is newer. I built that and took it out. A window can't order two saves by their text: when the other window saves the same prompt and then goes back to the earlier one, the comparison writes the replaced prompt over it. Source: review finding.
- Deferred: ordering a waiting edit against another window's save. It needs a revision for each stored edit, or a stored prompt that goes to the journal at once. #490 tracks the ordering of writes.
