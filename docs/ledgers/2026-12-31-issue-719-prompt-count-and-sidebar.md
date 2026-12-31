# Prompt counts after a tab switch, and sidebar changes from another window

Request: #719 and #722 · Plan: `719-prompt-count.md` and `722-sidebar-sync.md`

The **Prompt** tab of the Agent context panel can miss a change to the selected files while a tab switch is running (#719). The sidebar of a second window can miss a tab that another window adds, renames or closes while the same tab stays in front (#722). Both fixes were written before this run. The run took each through review and refactoring, with new test runs on build 90.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Refresh the count on Prompt after a tab switch (#719) | done | engineer · Orchestrate 1/2: Prompt counts after a tab switch | `fix(agent-mode): keep the count on Prompt right after a tab switch` |
| 2. Show tab changes from another window in the sidebar (#722) | done | pair · Orchestrate 2/2: Sidebar follows another window (#722) | `fix(workspaces): show another window's tab changes in the sidebar` |

## 1. Refresh the count on Prompt after a tab switch

- Decision: when the switch ends, Prompt asks once for the list of the files that are stored for the tab. It ignores changes during the switch as before, because the drawer may still be loading the first list. Source: approved plan.
- Decision: that request doesn't store the selection of the file view, which is the window's own tree of files. The file view leaves out files that it can't find, so storing its selection would remove them from the tab. The Selections tab does the same since #677. Source: approved plan.
- Decision: the test stops automatic token counts while it runs. One that starts early in the switch would otherwise be held in place of the final count, and the test would fail for the wrong reason. Source: review finding.
- Decision: before the switch may end, the test requires that the new files are neither loaded nor loading. The drawer loads files itself until it has drawn the first list, and that could hide the fault. Source: review finding.
- Decision: the handler is a named function. The Prompt tab's `resetOrRefresh` and `handleSelectionChange` no longer take `isVisible`, because every caller passed `true`. The modifiers that call these functions no longer check for a running switch, because the functions do. GitHub's older Swift compiler couldn't type-check the file list after the same modifier was added there (#677), so the body of the Prompt tab should stay short. Source: refactor review.
- Evidence: `testPromptCountsTheFilesSelectedJustBeforeATabSwitchEnds` passes with the change. With the handler switched off it failed in 2 of 2 runs, both times while waiting for Prompt to list both files. `AgentContextPanelTests` ran 11 tests with 0 failures on build 90. The check in the debug app is still to be done.
- Known and left: no test fails if the handler on Prompt stores the file view, and I tried it: the new test still passes. The file view has both files by then. `testAFileThatIsGoneForTheMomentStaysSelectedAfterATabSwitch` checks this for the Selections tab. Source: review finding.
- Known and left: a file that appears on disk during the switch, while the selection stays the same, isn't loaded again. The Selections tab does the same. Source: review finding.
- Deferred: both tabs have their own copy of the three refresh helpers, so a fix in one can miss the other, as #677 did. Sharing them would change older code in both tabs. I filed no issue for it.


## 2. Show tab changes from another window in the sidebar

- Decision: after a window takes over the other window's saved tabs, it compares its open and archived tabs with the lists that the sidebar has. It publishes the lists again if an ID, a name, a pin, a linked chat, or the order differs. Source: approved plan.
- Decision: the comparison leaves out prompt text, times, and selected files, so typing in one window doesn't redraw the other window's sidebar. The sidebar's own comparison types include the time of the last edit, and the check after a save compares whole tabs, so neither fits here. Source: approved plan.
- Decision: the tab in front isn't loaded again, and its editor keeps its text. If the tab in front changes, the load that already runs then publishes the lists. Source: approved plan.
- Decision: the lists are published after the window has protected its own open chats, unsaved files, and typed text. A tab that the merge keeps for one of these stays in the sidebar. Source: approved plan.
- Decision: publishing the lists after a merge doesn't check the tab in front for edits, as `loadComposeTabsFromWorkspace` does. The stored tab can have the other window's open folders while the file view still shows the old ones. The check takes that for an edit of this window, and a save can then undo the other window's change. `publishComposeTabs(of:)` in `PromptViewModel` holds the shared part. Source: review finding. The plan had named `loadComposeTabsFromWorkspace` for this.
- Decision: `PromptViewModel` makes the comparison, in `publishTabsAfterMerge(of:)`, because it holds the lists that the sidebar reads. `showWorkspaces` only decides whether there was a merge. Source: refactor review.
- Decision: only a merge publishes the lists. If a saved document lists a tab twice, the window takes it over without a merge, and the sidebar would crash on such a list. Source: orchestrator question, answered from the code.
- Evidence: `testTheSidebarFollowsAnotherWindowsTabsWithoutReloadingTheTabInFront` and `testDeletingAnArchivedTabInOneWindowUpdatesTheOtherWindowsArchive` pass with the change. Without it, the second window's sidebar had no row for the new tab, the renamed tab, or the linked chat, and its archive didn't change. The comparison of names, of linked chats, and of archives each has an assertion that fails without it. `AgentContextPanelTests` and `TabFilesInTwoWindowsTests` ran 23 tests with 0 failures on build 90. The check in the debug app is still to be done.
- Evidence: a temporary test closed a folder in the first window and then added a tab there, six times for each version. With the check for edits, the second window marked its tab as edited 6 times, and once its save opened the folder again. The final code did neither, and neither did a version with the new publication switched off.
- Known and left: if a saved document lists a tab twice, the sidebar stays as it was, because the window doesn't merge such a document. Source: orchestrator question.
- Known and left: no test checks that typing in one window leaves the other window's lists alone. If it published them again, the sidebar would show the same rows and only redraw more often. Source: refactor review.
- Known and left: no test in the repository fails if someone adds the check for edits back. The temporary test needs a pause until both windows have settled, and a tab that is still opening can have the mark for other reasons. Source: orchestrator's judgment, from the repository's test rules.
