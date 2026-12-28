# Keep the changes of other windows

Request: #493 · Plan: `workspace-saves-2026-12-27.md` (local, not committed)

When one workspace is open in two windows, a save in one window must not undo what the other window changed.

The runtime (`DomainWorkspaceContextAuthority`) holds the saved workspaces for the whole app and passes each accepted version on to the windows. Every window works on a copy of its own. In this ledger, the base is the runtime's version that such a copy comes from.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Merge two changed copies of a workspace | done | Review #493: keep other windows' changes | `feat(workspace): merge two changed copies of a workspace` |
| 2. Use the merge wherever a window takes a version from the runtime | done | Review #493: keep other windows' changes | `fix(workspace): keep the changes of other windows` |
| 3. Separate refactor pass | done | Refactor pass: #493 and #528 | `test(workspace): share the helper that reads the runtime's document` |

I wrote items 1 and 2 myself. The review session read them until it had no more findings, and edited nothing. I made the edits of item 3 that the refactor session proposed. The request limited the budget to one agent at a time and no Context Builder run.

## 1. Merge two changed copies of a workspace

- Decision: the merge compares the base, this window's copy, and the runtime's new version, field by field and tab by tab. A change made on one side stays. If both sides changed a prompt, this window's text stays in the tab, and the other text goes into a new tab named "<tab name> (other window)". A prompt that the other window emptied gets no such tab. For any other field that both sides changed, this window's value stays, except that folders and presets are merged one by one. Source: approved plan.
- Decision: the ID of such a copy tab is computed from the ID of its source tab. Every window and every later launch then finds the same copy, and later texts update it until somebody edits it. Source: approved plan.
- Decision: a copy tab keeps the worktree scope of its source tab, but not its pin, chat, or agent session. Without the scope, work started in the copy would run in the main checkout. The plan had left the scope out. Source: automated security review of the commit.
- Decision: the selected tab and the time of use don't count as changes. Neither do the workspace's `currentPromptText` and `selectedMetaPromptIDs`, which only repeat values of the selected tab. Otherwise two windows that show different tabs would each take the other's save for a change and save again. Source: approved plan, and a review finding for the two fields.
- Decision: a tab that one window closed comes back if the other window changed its prompt, name, pin, chat, agent session, Context Builder instructions, or prompt override. Source: approved plan, and a review finding for the last two.
- Evidence: `testEveryFieldChangedHereIsKept` goes over every stored property of a workspace and a tab. It fails when somebody adds a property and leaves it out of the merge.

## 2. Use the merge wherever a window takes a version from the runtime

- Decision: a version that this window sent becomes the base when the runtime reports the digest of exactly those bytes. The revision alone can't show it, because another window's write can take that number first. Source: approved plan.
- Decision: a tab with a loaded chat, or with a pin, used to replace the runtime's version of the tab as a whole. After a merge, a tab with a loaded chat keeps only its link to the agent session, and it stays open. A pin protects nothing after a merge, so a pinned tab that another window closes is closed here too. My first version still put a closed pinned tab back, so one window could never close it while another one showed the workspace. Source: approved plan, and a review finding for closed tabs.
- Decision: when a duplicate cleanup fails, its change is taken out of the window's copy and out of the base, and the runtime's version then decides. A duplicate cleanup moves the tabs of workspaces with the same folders into one of them. It then retires the others, which hides them and records where their tabs went. The merge makes taking it out necessary. A cleanup changes the window's copies before it saves, and the next version from the runtime used to replace them. The merge would keep the failed cleanup as a change of this window: the remaining workspace would have the tabs of the duplicate, or the duplicate would be hidden without a record of where its tabs went. Source: user.
- Decision: taking it out is a merge too, so edits made during the cleanup stay. My first version put the old workspace back only if nothing had changed since. It did nothing after an edit in this window or a save in another one, which are the usual reasons for a failed cleanup. Source: review finding.
- Decision: the saves of a cleanup and of a restored workspace count as sent by this window too. Otherwise the base would still be the hidden version after a restore, and this window would undo the next hide in another window. Source: review finding.
- Decision: the catalog revision, which rises with every created workspace, decides first which of two versions is newer. The workspace's own revision comes second. A workspace that was deleted and created again under the same ID starts at revision 1, and the window would ignore it as outdated. Source: my own choice, after a review finding about a deletion that the runtime doesn't report.
- Decision: `DomainWorkspacePresentationBridge`, which passes versions on to a window, compares with the base instead of its own list of digests. It treats a workspace as unchanged only if it has passed it on before. The result of a creation can set the base first. The window would then not learn where the file is until another workspace changes, and every save after a rename would fail. Source: approved plan, and a review finding for the condition.
- Decision: three rows of `testTypedTextReachesItsOwnTab` have new expectations. In "another window saved newer text", the editor shows another window's text at once, where it used to keep the old text until the next save. In the two rows of `anotherWindowBringsBackSavedText`, a text whose save was canceled stays, where the other window's text used to replace it. Source: approved plan for the first row. The other two are my own choice, because they follow from keeping unsaved text.
- Decision: one pull request with two commits and about 425 changed source lines, because the merge has no effect without its callers. Source: user.
- Rejected: letting the runtime report the deletion mentioned above. Every window would then drop the workspace together with text that isn't saved yet.
- Rejected: showing the result of a cleanup only after its save. Nothing would have to be taken out then, but the checks inside that save would have to change.
- Evidence: with the code of `main`, the row "another window saved newer text" failed, and so did `testAPinnedTabTakesAnotherWritersChanges`, `testTwoPromptsForOneTabAreBothKept`, `testTextStillInTheEditorIsKeptBesideAnotherWritersText`, and `testGoingBackToAnEarlierTextStaysAnEdit`. Each showed the loss that #493 describes. I didn't run the later tests with that code. All 162 tests in the nine affected suites pass with the change. Formatting and lint are clean.
- Evidence: I switched off 22 parts of the change one at a time, and each time at least one test failed. For the failed cleanup, that is `testAFailedCleanupKeepsItsTabOnlyIfTheRuntimeHasIt`. Two of the tests came out of this check: `testARunningSaveDoesNotUndoAnotherWritersChange` now also covers a workspace that isn't shown, and `testGoingBackDuringASaveStaysAnEdit` covers that a window recognizes its own save while the file is still being written.
- Not checked yet: the app itself with two windows.
- Known and left: if a creation in another window, a delayed list reload, and two saves of this window overlap within milliseconds, an older version can count as newer. The reviewer doesn't expect it in practice, and closing it needs a new field in the runtime's snapshots.
- Deferred: #489, a save that's already running can overwrite another window's change when this window has nothing unsaved. It can also remove a tab that was just pinned or edited there. #488, a window can record a newer revision without its content. #522, the sidebar can show an old tab name until the next save.
- Deferred: #528, a window that switches to a workspace can show the file by itself. This change must go into the same release candidate as the fix for it. The merge would take what differs in an outdated file for changes of this window and write it over newer ones.

## 3. Separate refactor pass

- Decision: an agent that hadn't seen the change looked at #493 and #528 together. In `PromptEditSaveTests`, `testGoingBackDuringASaveStaysAnEdit` and the helper `saveElsewhere` repeated the steps that read the runtime's version of a workspace. Both now use `runtimeWorkspace`, which moved from `WindowLaunchRestoreTests` into the shared test helpers. The app's code stays the same. Source: refactor pass.
- Rejected: dropping `workspaceID` from the entries of `sentDocuments`, the window's list of what it has sent to the runtime, although the `workspace` in each entry has the same ID. It would mean editing `forgetDocuments`, `forgetOlderDocuments`, and older test code, which this change doesn't touch.
- Evidence: with this commit, all 188 tests in the nine suites of item 2, `DebugProfilePersistenceIsolationTests`, and `WorkspaceSwitchPresentationTests` pass. The app and `repoprompt-mcp` build. Formatting and lint are clean.
