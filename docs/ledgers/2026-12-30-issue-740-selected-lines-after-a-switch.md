# Run ledger: selected lines stay when a workspace opens

Request: #740 · Plan: local, one page; its decisions are below

If the tab in front had only some lines of a file selected, opening its workspace turned them into the whole file about a second later.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. A workspace switch keeps the selected lines | done | none, written by two builders, one after the other | `fix(workspace): keep selected lines when a workspace opens`, `fix(workspace): keep the lines of other files after an edit` |

## 1. A workspace switch keeps the selected lines

- Decision: the end of a switch no longer loads selected lines into the file view. The switch already loads the tab in front once the folders are there. The file view then loaded the lines a second time when the switch was announced, but for the workspace without a tab. The app saves them for each tab, so it found none and cleared them. That second load is gone. Source: plan.
- Decision: the end of a switch no longer clears the file view's current tab. Without that tab, a later change of the lines was saved for the workspace and not for the tab. A click during the switch can also have brought another tab to the front, and that tab stays. Source: plan.
- Decision: the retry from #687 is removed. It loaded a tab again if the end of the switch had cleared it, and nothing clears it now. #687 kept that reset because removing it changes which lines the file view looks up after a switch. That lookup was the fault here. Source: plan.
- Decision: without a workspace, the file view still drops its tab and its lines. Source: plan.
- Decision: lines that an earlier save has already lost don't come back. The workspace file no longer has them. Source: plan.
- Decision: when a file is edited, the file view takes over only that file's lines, and only if it had the lines that the app started from. Before, it replaced the lines of the whole folder with the saved ones. Those can be older, because an agent's selection isn't saved there, so other files turned into whole files. On `main`, that needed a click on a tab first. The first commit made it possible in every opened workspace. Source: review.
- Decision: a window no longer loads the saved lines after another window has written them. That replaced the lines of the whole folder in the same way. Another window's change arrives with the tab. Source: review.
- Changed test: the late click from #687 waited until the end of the switch had cleared the tab. It now waits until the switch has returned, and still checks both tabs in both windows and in the file. Source: plan.
- Changed test: the Add list test for a copy of a workspace, from #676, no longer waits before it selects its lines. It waited because of this fault. Source: request.
- Decision: the fix was written on build 89 and moved onto build 90 (`5240655f0`) without a conflict. #769 had changed other parts of the same file. All results below come from build 90. Source: request.
- Evidence: with the old second load, reset and retry put back, both new tests for opening failed, one for a switch and one for a launch restore. The file view, the tab after a token count and the saved workspace file each had the whole file and not line 1. The third new test changed the selection to line 2 after a switch. The line was saved for the workspace, and the tab kept line 1.
- Evidence: with only the second load put back, both tests for opening failed again. With only the reset put back and no retry, the clicked tab had no files in both windows and in the file.
- Evidence: with the first commit, all 33 tests in the two suites for launch restore and shared tabs passed, and so did 32 in three suites that use the same code, along with formatting, lint and the `RepoPrompt` build.
- Evidence: a new test has two windows on the same tab. An agent selects lines in two files, and one file is edited. On `main` (`5240655f0`), both windows kept the lines of the other file. With only the first commit, both lost them. With only the first of the two decisions about edits, the second window lost them. With only the second one, the first window and the workspace file lost them. With both, nothing was lost.
- Evidence: with both commits, all 34 tests in those two suites and the 32 in the other three passed, along with formatting, lint and the build.
- Evidence: a throwaway probe repeated this with an edit that moves the lines. It had marks from an earlier edit and no text of the file. With only the first commit, both windows lost the other file's lines. `main` kept them but didn't move the lines of the edited file. With both commits, they moved, the other file kept its lines, and the second window had the same after the first one's save.
- Evidence: in a second probe, one window cleared its selection. On `main` and with only the first commit, both windows then had the files as whole files. With both commits, both were empty. That was one run each, and no test covers it.
- Limit: the fault with an edited file needs more than the edit. The app must have the file's old text and must have saved the lines with the date of that text, or an earlier edit must have left marks for them. Without these, the app skips the file and nothing is lost. I found nothing in the app that loads such a text into the file view today, so the new test loads it itself. In the app, only saved marks should lead there.
- Decision: `isRootFolderLoaded`, the set it reads and three keys of the save notification have no use anymore. They stay for a later cleanup. Source: request.
- Not shown: the tests restart the runtime that stores workspaces and restore a window from its saved entry. They don't quit the app. The live check in the debug app remains.
