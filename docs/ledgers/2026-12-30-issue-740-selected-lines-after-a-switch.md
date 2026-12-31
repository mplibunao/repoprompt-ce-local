# Run ledger: selected lines stay when a workspace opens

Request: #740 · Plan: local, one page; its decisions are below

If the tab in front had only some lines of a file selected, opening its workspace turned them into the whole file about a second later.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. A workspace switch keeps the selected lines | done | pair · Orchestrate 1/1 (#740): keep selected lines when a workspace opens; engineer · Refactor #740: selected lines after a switch | `fix(workspace): keep selected lines when a workspace opens`, `fix(workspace): keep the lines of other files after an edit`, `fix(workspace): keep an edit's lines in their own tab` |

## 1. A workspace switch keeps the selected lines

Two builders wrote the first two commits before this run. The run reviewed them with Context Builder. The third commit has the fix for what the review found, and the refactoring.

- Decision: the end of a switch no longer loads selected lines into the file view. The switch already loads the tab in front once the folders are there. The file view then loaded the lines again for the workspace without a tab. The app saves them for each tab, so it found none and cleared them. Source: plan.
- Decision: the end of a switch no longer clears the file view's current tab, and the retry from #687 that repaired this is gone. #687 kept that reset because removing it changes which lines the file view looks up after a switch. That lookup was the fault here. Without a workspace, the file view still drops its tab and its lines. Source: plan.
- Decision: after an edit, the file view takes over only the edited file's lines, and only if it had the lines that the update started from. Before, it replaced the lines of the whole folder with the saved ones. Those can be older, because an agent's selection isn't saved there, so other files turned into whole files. On `main`, that needed a click on a tab first. The first commit made it possible in every opened workspace. Source: review.
- Decision: a window no longer loads the saved lines after another window has written them. That replaced a whole folder in the same way. Another window's change arrives with the tab. Source: review.
- Decision: the update after an edit compares with the tab that is in front when it writes. It used the tab from its start, so after a change of tabs the wrong tab got the edited file's lines. A temporary probe showed this before the change and not after it. No test covers it, because it would need a new hook in the app. Source: review.
- Decision: the fix was moved from build 89 onto build 90 (`5240655f0`) without a conflict. #769 had changed other parts of the same file. Source: request.
- Changed tests: the late click from #687 waited for the reset that this change removes, and now waits for the end of the switch. The Add list test for a copy of a workspace, from #676, had a wait because of this fault, which I removed. Source: plan and request.
- Evidence: the review took three rounds with two reviewers, until only small remarks were left. The refactoring review asked for nothing that the fix needs. Its follow-up found that the test with two windows didn't protect the condition "only if it had the lines that the update started from". The test now saves other lines than the agent selects, and it does.
- Evidence: with all three commits, 34 tests in the two suites for launch restore and shared tabs passed, and so did 32 in three suites that use the same code, along with formatting, lint and the `RepoPrompt` build. The final tests on older code, all on build 90:

  | Code | Opening, by a switch and by a launch restore | Change of lines after a switch | Edit of one file, two windows |
  | --- | --- | --- | --- |
  | `main` | both failed | failed | passed |
  | First commit only | passed | passed | failed |
  | Without the limit to the edited file | passed | passed | failed |
  | Without the limit to unchanged lines | passed | passed | failed |
  | Second window still loads the saved lines | passed | passed | failed |

- Limit: lines that an earlier save has already lost don't come back.
- Limit: the fault with an edited file needs more than the edit. The app must have the file's old text and must have saved the lines with the date of that text, or an earlier edit must have left marks for them. I found nothing in the app that loads such a text into the file view today, so the test loads it itself, and no saved marks on my Mac.
- Limit: a line with saved marks doesn't move in a second window if the first window shows another tab. A trial fix could have dropped a file that was just selected in the second window, so it was taken out again.
- Limit: a click on another tab a few milliseconds after the folders appear can still leave older lines in the file view, in 3 of 108 tries. The load of the folders then writes the saved lines over the ones from the click, and the plan leaves that load alone. On `main`, the lines were lost in 24 of 24 tries. Without a click, 60 of 60 openings were right.
- Deferred: a cleanup of code without a use: `isRootFolderLoaded`, the set it reads, three keys of the save notification, both `notificationSourceID` properties, and the functions of the file view that still replace a whole folder's lines and have no caller.
- Deferred: seven arguments go through every step of the update after an edit and could be one value. That's a change of its own.
- Not shown: the tests restart the runtime that stores workspaces and restore a window from its saved entry. They don't quit the app. The live check in the debug app remains.
