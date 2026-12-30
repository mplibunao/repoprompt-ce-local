# Run ledger: The open context panel follows another window

Request: #677 · Plan: none, the request approved a short plan

When two windows showed the same tab, the open Agent context panel in one didn't show files that the other one added.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Tell the open panel about files from another window | done | none, written by the orchestrator; pair, for the reviews and the refactor pass | `fix(agent-mode): show another window's files in the open context panel` |
| 2. Split the file list's modifiers for an older compiler | done, waits for the hosted run | none, written by one builder | `refactor(agent-mode): split the modifiers of the panel's file list` |

## 1. Tell the open panel about files from another window

- Decision: the window sends the existing "selection changed" event, which the panel and its Add list already follow. Source: request.
- Decision: no part of the panel stores the file view anymore when it gets that event. It still does when it's opened, when a preset is chosen and before its own actions. The event always follows a write, so there's nothing left to store. A first version sent the event only after the file view had the new files. The first review found an order of events in which it still came too early and the old files would have come back. The second review found that the outer panel also stored the file view, through the token count's lookup of the selection. Source: review findings.
- Decision: the window sends the event at the end of the merge, after it has protected the tab's new files and shown the new text. Something that stores the file view then still can't bring the old files or text back. Source: review finding.
- Decision: there's no test for a save that arrives while the window opens the workspace. Since #676, the end of each workspace switch sends the same event for the tab in front, so such a test passes without this change too. A first one was dropped for that reason. From the code, that event also covers a file whose folder isn't loaded yet when the other window's save arrives, because the switch waits for the workspace's folders first. It doesn't wait for the app's folder with Git data, and a folder that fails to load doesn't stop it. No test shows this for a file that another window selects meanwhile, so #728 stays open for that case too. Source: orchestrator judgment, confirmed by a review.
- Decision: the panel ignores the event during a tab switch, but refreshes at the end of one since #676, which still applies. Source: review finding.
- Decision: an open Add list takes the tab's stored files whenever the panel has finished loading a list, not the ones that this list was requested for. If two saves come close together, the older list can arrive after the second event, and a click on a folder then removed selected parts of files. Source: review finding.
- Decision: Add reads the tab's stored files again when its list opens, not only at the click. It doesn't open if the panel's workspace and tab aren't the ones from the click anymore. In the app, the panel can still have its old tab ID for a moment after a tab switch in the same workspace. The list then opens for the old tab, and the switch closes it. No write to the wrong tab was found. A save that arrived in between was missing in the list, and a click on a folder then removed selected parts of files. Build 89 has the same gap, but the fix is small. Source: review finding, request.
- Decision: this change and #676 are merged in one pull request, #676 first. From the code, without this change, the event from #676 can make the panel store an incomplete file view while a workspace opens. Source: review finding, request.
- Decision: the event has the same source as an agent's write. The file view ignores that source, which is right, because it's updated separately. Source: orchestrator judgment.
- Decision: the test checks that both windows come to rest, not that the second one saves nothing. The request asked for the latter, but the second window already saves once after a takeover without this change, and without a panel. Source: orchestrator judgment, accepted by the request's owner.
- Decision: that check waits half a second per window and round, because a window stores typed text and changed files with a delay, and nothing tells that it has none left. Source: orchestrator judgment.
- Evidence: every listener of the event was read. None marks the workspace as changed or starts a save.
- Evidence: a throwaway probe with the first version read the shared document's revision. One save in the first window was followed by two more revisions, and then neither window changed it. That was the same with and without the change, and with no panel, the panel, and the panel with an open Add list, twice each. It wasn't repeated for the final version, whose test only checks that the revision settles.
- Evidence: the three new tests passed three times, along with 151 tests in the suites around the panel and the workspace, lint and the app build. Without the event, the takeover test ran into its time limit. With an older list allowed to overwrite the ticks, the test for that lost the selected part of a file. So did the test for Add when its list opened with the files from the click.
- Evidence: with an earlier version of this branch, four faults were put back one at a time, and the takeover test failed each time: no event, an early event with a panel that stores the file view, the same with only the Prompt tab storing it, and a window that marks the workspace as changed after each takeover. Only the first of them was repeated for the final version.
- Evidence: with the early event and a panel that stores the file view, a removed file together with a moved folder brought the old files back, also in the runtime's document, in 5 of 5 tries. With the fix, the removal was kept in 15 of 15. That was the same earlier version. A file in a new folder got its row as soon as the folder was loaded.
- Deferred: a new folder with a selected file that arrives during a tab switch can leave that file's row out of the panel until the tab's files change again. That takes both at the same moment, so it isn't handled here, see #728. Source: review finding, orchestrator judgment.
- Deferred: an order-only save while a folder still loads, see #732. Source: review findings, request.
- Deferred: the live check in the debug app, for #677.

## 2. Split the file list's modifiers for an older compiler

- The hosted run of the release candidate failed. GitHub's runner has Xcode 26.6, and its compiler couldn't type-check the file list's body in reasonable time. Xcode 27.3 compiles it, so the local checks passed. #676 had made that chain of modifiers longer.
- Decision: the chain is split into properties of the same view, and its longer closures are functions. The modifiers, their order and the view's type don't change. View modifiers of their own would have added a layer. Source: request, orchestrator judgment.
- Evidence: Xcode 27.3's compiler shows the same error if its newer solver optimizations are switched off. The smallest solver limit with which the file compiles that way is about 207,000 for build 89 (`e32f0cf7b`), over 1,000,000 before the split and 352 after it. With its normal settings, it is 664, 808 and 124. This isn't the runner's compiler, so only the hosted run shows whether that accepts the file.
- Evidence: the five other views that this branch changed need the same limit as on build 89, so they aren't split.
- Evidence: all 66 tests in the six suites around the panel and the selection passed, ten of them with the panel open in a real window, along with formatting, lint and the `RepoPrompt` build.
