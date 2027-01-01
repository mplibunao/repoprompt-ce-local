# Run ledger: warn before edits in a read-only workspace are lost

Request: #716 · Plan: `716-read-only-workspace-2026-12-31.md` (local, not committed)

The app makes a workspace read-only when it can't trust one of the workspace's files, for example a damaged journal. The journal is the file that keeps edits until they are saved. The window still takes text that the app can't keep. This run makes the window say so, and makes an ordinary close or quit ask before that text is lost.

The runtime (`DomainWorkspaceContextAuthority`) holds the saved workspaces for the whole app. Its catalog lists them. Each window works on copies of its own.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Warn while editing | done | pair · Orchestrate 1/2: #716 warn while editing, engineer · Refactor: #716 item 1 | `fix(workspace): warn while a workspace is read-only` |
| 2. Ask before an ordinary exit loses edits | done | pair · Orchestrate 2/2: #716 ask before an exit loses edits, engineer · Refactor: #716 item 2 | `fix(app): ask before an exit loses edits in a read-only workspace` |
| 3. Give the banner its own place, and keep the close question | done | design · Design 3: #716 where the read-only banner goes, pair · Orchestrate 3/3: #716 banner row and close question | `fix(app): give the read-only banner its own row` |

## 1. Warn while editing

- Decision: the window keeps the health of the catalog apart from the health of each workspace. A damaged catalog blocks every save, also of a workspace whose own files are fine, so a good check of one workspace must not clear the warning. Source: approved plan.
- Decision: the warning, a banner, appears after two seconds. Item 3 says where. The runtime checks its files again about a second after launch, and the window doesn't mention a refusal that ends there. Recovery or a switch clears it at once, and a close cancels one that is still waiting. Source: approved plan.
- Decision: the banner is only for a workspace that the runtime itself made read-only. It doesn't appear for a temporary or removed workspace, for a conflict with another program's change, or for a write that fails for another reason. Source: approved plan.
- Decision: for a read-only workspace, both **Workspace Not Saved** and **Workspace Switch Blocked** advise copying the edits, also when the save gave up for another reason first. Saving again can't help then. The log keeps the original reason. Source: approved plan, and a review finding for the log.
- Decision: the answer to a failed write no longer changes a workspace's health in the window. It has the health from before the write. If the runtime found the file damaged in the meantime, that answer took the warning away. Source: review finding.
- Evidence: four new tests in `PromptEditSaveTests` cover a damaged journal, a recovery during the delay, an older write that fails after a refusal, and a damaged catalog in an open window and in a new one. I switched off each protection alone, and one of the four tests failed each time. The protections are the delay, the advice, the advice after another failure, the catalog's health in both kinds of update, and the rule for a failed write.
- Decision: the four places that update a window from the runtime's state each keep building the arguments themselves, although the code repeats. The repetition is older than this change. Source: refactor review, and orchestrator judgment.
- Known and left: a check that takes longer than the delay can show the banner for a moment. Source: approved plan.
- Known and left: a save that ends in a conflict can also carry a workspace's older health (`saveWorkspace` in `DomainWorkspaceContextAuthority`). It needs a file that gets damaged during that save, and the next refused save brings the warning back. Source: the item's agent, from the code.

## 2. Ask before an ordinary exit loses edits

- Decision: closing a window and quitting the app ask when a saved workspace is known to be read-only and has edits that the app can't keep. This is an exception to the rule of the [ledger of #568](2026-12-28-issue-568-keep-the-edits-of-a-refused-save.md) that an exit goes on after a refused save and logs the loss. Those refusals mostly pass, but a damaged journal loses the text at every exit. The banner alone isn't enough, because an exit can come before it appears, and the window can be behind another one. Source: approved plan.
- Decision: the question comes before the shutdown starts and doesn't try to save first, so an exit never waits for the disk. The 3 seconds for the saves and the 1 second after the agents have stopped are unchanged, and count from the answer. Source: approved plan.
- Decision: what counts as an edit is the comparison that already decides whether a switch stops. It covers every workspace of a window, also one that isn't shown, and text that an editor still holds back. Source: approved plan.
- Decision: a stop by SIGTERM asks nothing, and it ends a quit question that is open. Tools stop the app that way, and nobody may be there to answer. Source: approved plan.
- Decision: while a close question is open, another attempt to close the window doesn't close it, even if nothing is at risk anymore. This now also holds for the question about running work. Source: approved plan, and a review finding.
- Evidence: `PromptEditSaveTests` covers a close, and a quit with the edit in another window. Both tests type and exit before the banner appears, cancel, confirm, and compare the stored files. A third test checks that a quit finds the edits in every open window, also in a workspace that no window shows. `WindowCloseCoordinatorPolicyTests` covers the wording, and `AppTerminationSignalRoutingTests` a quit without anything to lose and a signal with and without an open question. I switched off seven protections one at a time, and a test failed each time. They are the check for edits at a close, the look at the other windows at a quit, the independence from the banner, the text that an editor still holds back, the refusal of a second attempt to close, and the two rules for a signal.
- Evidence: a small separate AppKit program showed that `abortModal()` ends the question and the shutdown then runs. The alerts, the sheet and a real SIGTERM haven't been checked in the app.
- Known and left: a crash, a forced exit, and a stop by SIGTERM can still lose text. So can an exit from a workspace that the runtime refused to create. Source: approved plan.
- Known and left: an unattended quit that goes through the app, such as one by a script or at logout, can wait for the answer. Source: approved plan.
- Known and left: a file that is selected less than about 150 ms before the exit can be missed. The ledger of #568 accepts the same for a switch. Source: the item's agent, from the code.

## 3. Give the banner its own place, and keep the close question

A run of the debug app showed two faults in items 1 and 2. The banner lay over the sidebar's Search field, the headings in the middle, and the top of the side panel. The question **Close Window?** disappeared when a quit question opened.

- Decision: the banner has its own row at the bottom of the main window, under the message field. The columns of the split view take their space from AppKit and don't make room for a SwiftUI inset around them. The inset at the top therefore moved nothing. Source: a finding from the debug app, and a design agent.
- Decision: not a row at the top. With the sidebar collapsed, AppKit then drew its fade for scrolled content over the top of the middle and the side panel. A bar below the title bar would have needed more code and didn't grow with a long name. Source: design agent, measured in a separate program.
- Decision: a long workspace name wraps. Cutting the text would remove the advice at its end first. A name of about 340 characters takes three lines at the window's minimum width of 948 points. Source: design agent.
- Decision: the close question comes back after a canceled quit. AppKit ends the sheet as soon as the user quits, before it asks the app. The coordinator then checks again and asks only if something is still at risk. Source: a finding from the debug app, and orchestrator judgment, because it took a few lines and no new state.
- Evidence: the real window, hosted in a temporary test with the old and the new layout, shows the fault before and nothing covered after, at widths of 948, 1100 and 1452 points. The focus, the text, and the views stayed the same. No test holds the layout, because that would only test SwiftUI.
- Evidence: `testACanceledQuitBringsTheCloseQuestionBack` covers the returning question. It sends the sheet's answer itself and doesn't quit. It failed for each of five deliberate breaks: the question doesn't come back, it comes back under the open quit question, it comes back after the window has closed, it shows the old text, and the window closes without a question. Another, temporary test with a real sheet and a real quit passed with the change and failed without it.
- Known and left: when a chat rests at its end and the banner appears, the message field moves up over the chat's last line. The button for scrolling to the end brings it back. The chat doesn't follow its end when its window gets lower, with or without the banner. Source: the item's agent, and orchestrator judgment.
- Known and left: the banner for blocked settings (`GlobalSettingsPersistenceBlockBanner`) uses the same kind of inset and lies over the content too. It's older than this change. Source: design agent.
