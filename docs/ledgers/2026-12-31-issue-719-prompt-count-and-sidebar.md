# Prompt counts after a tab switch, and sidebar changes from another window

Request: #719 and #722 · Plan: `719-prompt-count.md` and `722-sidebar-sync.md`

The **Prompt** tab of the Agent context panel can miss a change to the selected files while a tab switch is running (#719). The sidebar of a second window can miss a tab that another window adds, renames or closes while the same tab stays in front (#722). Both fixes were written before this run. The run took each through review and refactoring, with new test runs on build 90.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Refresh the count on Prompt after a tab switch (#719) | done | engineer · Orchestrate 1/2: Prompt counts after a tab switch | `fix(agent-mode): keep the count on Prompt right after a tab switch` |
| 2. Show tab changes from another window in the sidebar (#722) | pending | | |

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
