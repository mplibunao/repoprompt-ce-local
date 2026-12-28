# Keep unsaved edits after a failed agent start

Request: #566 · Plan: `workspace-saves-2026-12-27.md` (local, not committed)

When an agent couldn't start, the recovery after it could throw away changes that weren't saved yet.

An agent start makes a new tab, called the start's tab here, or uses an earlier tab, and puts a link to its session there. If the start fails, the recovery takes that back: it removes the start's tab, or only the link from the earlier tab. The runtime (`DomainWorkspaceContextAuthority`) holds the saved workspaces for the whole app, and every window works on a copy of its own. In this ledger, a successor is another session that has taken the tab over before the recovery was done. The [ledger of #493](2026-12-28-issue-493-keep-other-windows-changes.md) describes the merge that this change uses, and the [ledger of #528](2026-12-28-issue-528-take-every-workspace-from-the-runtime.md) describes `takeIn`, which merges the runtime's version of one workspace into the window's copy.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Keep unsaved edits after a failed agent start | done | Review #566: a failed start keeps unsaved edits, Refactor pass: #566, Review: two repairs and #566 | `fix(workspace): keep unsaved edits after a failed agent start` |

I wrote the change myself. The review and refactor sessions edited nothing. The second review covered this change and #605 together, after the sessions in the table, and the light pass on both ledgers also read the code. The budget was one agent at a time and no Context Builder run.

## 1. Keep unsaved edits after a failed agent start

- Decision: the two functions that finish the recovery, `reconcileRecoveredAdmission` and, for a successor, `reconcileCanonicalAdmissionSuccessor`, now merge the runtime's version with `takeIn`. They used to replace the window's copy with it when nothing had changed during the recovery, so an edit from before the recovery was lost. Source: approved plan.
- Decision: the recovery no longer marks the workspace as saved. The old code did, so the next save wrote nothing, even if the editor still showed the lost text. Now the next save runs. After a failed start without any edits, that is one extra save. Source: approved plan.
- Decision: if a successor has an earlier tab, the window keeps its version of the tab and takes only the successor's session. If both changed the prompt, the window's text stays, and the successor's text goes into a tab named "<tab name> (other window)". Source: review finding.
- Decision: text typed into the start's tab goes away with that tab. If a successor has the tab, the text doesn't land in the successor's prompt either. Source: review finding for the second part, my own choice for the first.
- Decision: if a successor has the tab, the recovery first calls `storeTypedInstructions`, as an ordinary tab switch does. The successor's tab can come to the front, and its Context Builder instructions would replace the ones being typed, because the editor stores those only after half a second. A tab switch also stores what the file view shows, such as the open folders. The recovery doesn't, because the file view can still show the files of the start's tab after the recovery has removed it. Source: second review for the behavior, light pass for the limit.
- Decision: a version from the runtime that arrives during the recovery can bring the start's tab or link back. The recovery therefore removes them once more before it merges. Source: my own choice.
- Decision: the folders of the shown workspace now follow the runtime's list after a recovery too, because `takeIn` loads them. The ledger of #528 had left that open. Source: review finding for #528.
- Decision: #648 is closed as a duplicate. It described the same loss for the prompt, file selection, pin, and Context Builder overrides of a background tab. `testAFailedStartKeepsUnsavedEdits` covers this and replaces `testActiveRecoveryPreservesUnrelatedLivePromptProjectionEdits`. Source: user.
- Evidence: `testAFailedStartKeepsUnsavedEdits` has eight cases: the start's tab or an earlier one, with and without a successor, in a workspace that is shown and in one that isn't. Each checks the window's copy and the file after the next save, and the four with a shown workspace also check the visible tabs. With the code before this change, seven of them fail. The eighth, the start's tab with a successor in a workspace that isn't shown, passes there too. With the change and #605 on top of it, all 202 tests in the eleven suites that the ledger of #528 lists pass. The app and `repoprompt-mcp` build. Formatting and lint are clean.
- Evidence: the test also fails when the waiting text isn't stored first, and when a successor always leaves the window its own tab. The final review had asked for both.
- Evidence: `testARecoveryThatShowsAnotherTabStoresTheInstructionsFirst` fails if the recovery doesn't store the typed instructions first. The test uses a listener instead of the real editor.
- Not checked yet: the app itself.
- Known and left: if the window shows another workspace when the recovery ends, the kept edit waits for the next save of its own workspace. Quitting the app before that loses it, which is #651. Source: review finding.
- Known and left: if the start's tab is in front when the recovery removes it, the file view keeps showing that tab's files, and the next save stores them in the tab that comes to the front. That's #647. Source: light pass.
- Known and left: if somebody archives an earlier tab while the recovery runs and a successor takes it, unsaved text in it is lost, as before. Source: refactor pass.
- Known and left: after a takeover, the tab "<tab name> (other window)" is stored, but the window shows it only after the next save or tab action. #522 is about the same gap for other changes. Source: review finding.
- Known and left: if this window already shows the start's tab with the successor's session, text typed there before the recovery ends is lost. Keeping it would also keep text typed before the takeover, which goes away with the start. Source: review finding.
- Known and left: another window with unsent text in the start's tab keeps that tab with its old link, and its next save brings the tab back. Source: review finding.
