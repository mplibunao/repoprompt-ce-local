# Run ledger: selected lines stay when a workspace opens

Request: #740 · Plan: local, one page; its decisions are below

If the tab in front had only some lines of a file selected, opening its workspace turned them into the whole file about a second later.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. A workspace switch keeps the selected lines | done | none, written by two builders, one after the other | `fix(workspace): keep selected lines when a workspace opens` |

## 1. A workspace switch keeps the selected lines

- Decision: only the load of a tab puts its selected lines into the file view. The switch already loads the tab in front once the folders are there. The file view then loaded the lines a second time when the switch was announced, but for the workspace without a tab. The app saves them for each tab, so it found none and cleared them. That second load is gone. Source: plan.
- Decision: the end of a switch no longer clears the file view's current tab. Without that tab, a later change of the lines was saved for the workspace and not for the tab. A click during the switch can also have brought another tab to the front, and that tab stays. Source: plan.
- Decision: the retry from #687 is removed. It loaded a tab again if the end of the switch had cleared it, and nothing clears it now. #687 kept that reset because removing it changes which lines the file view looks up after a switch. That lookup was the fault here. Source: plan.
- Decision: without a workspace, the file view still drops its tab and its lines. Source: plan.
- Decision: lines that an earlier save has already lost don't come back. The workspace file no longer has them. Source: plan.
- Changed test: the late click from #687 waited until the end of the switch had cleared the tab. It now waits until the switch has returned, and still checks both tabs in both windows and in the file. Source: plan.
- Changed test: the Add list test for a copy of a workspace, from #676, no longer waits before it selects its lines. It waited because of this fault. Source: request.
- Decision: the fix was written on build 89 and moved onto build 90 (`5240655f0`) without a conflict. #769 had changed other parts of the same file. All results below come from build 90. Source: request.
- Evidence: with the old second load, reset and retry put back, both new tests for opening failed, one for a switch and one for a launch restore. The file view, the tab after a token count and the saved workspace file each had the whole file and not line 1. The third new test changed the selection to line 2 after a switch. The line was saved for the workspace, and the tab kept line 1.
- Evidence: with only the second load put back, both tests for opening failed again. With only the reset put back and no retry, the clicked tab had no files in both windows and in the file.
- Evidence: with the fix, all 33 tests in the two suites for launch restore and shared tabs passed, and so did 32 in three suites that use the same code, along with formatting, lint and the `RepoPrompt` build.
- Not shown: the tests restart the runtime that stores workspaces and restore a window from its saved entry. They don't quit the app. The live check in the debug app remains.
