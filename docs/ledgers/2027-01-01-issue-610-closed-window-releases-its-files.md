# Run ledger: a closed window releases its files

Request: issue #610 · Plan: `deleted-workspaces-and-closed-window-files-2026-12-31.md`

The file list of a closed window stayed in memory until the app quit. This run frees its `WorkspaceFilesViewModel` and `WorkspaceFileContextStore` once the window has disappeared. The views of the closing window don't change.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Release the file list and store of a closed window | done | engineer · Orchestrate 2/2: 610 closed window releases its files | `fix(workspaces): free a closed window's file list and store` |

## 1. Release the file list and store of a closed window

- Decision: the branch starts at build 91 (`e0868117b`) instead of the plan's build 90. The three subscriptions in `WorkspaceFilesViewModel.swift` moved up to line 1458 with unchanged bodies. Source: the request.
- Decision: `subscribeToWorkspaceStoreDeltaEvents` and `subscribeToCodemapMarkerReadinessUpdates` capture the store separately and keep the view model in memory only while they handle an event, as `subscribeToCodemapRootStatusUpdates` already did. Before, each kept the view model in memory for as long as its stream ran, which was until the app quit. Source: approved plan.
- Decision: the close doesn't unload folders or clear the selection, because that would change what the closing window shows. Source: approved plan.
- Decision: the test waits for the app's own `_git_data` folder before it records which folders the window shows. A workspace switch loads that folder after it returns, so the comparison could otherwise fail by chance. Source: orchestrator judgment.
- Evidence: `testClosingAWindowStopsOnlyItsOwnFileWatchers` now also waits for the view model and the store to be freed, with one assertion for each. One build with temporary switches:

  | Behavior in the build | Watcher and folder checks | View model and store |
  | --- | --- | --- |
  | This change | pass | both freed |
  | Old first listener | pass | both still in memory after 10 seconds |
  | Old second listener | pass | both still in memory after 10 seconds |
  | Both old listeners | pass | both still in memory after 10 seconds |

- Evidence: the whole `WindowCloseFileWatcherTests` suite, 2 tests without a failure, with lint and the app build.
- Known limit: a file that changes in the last 300 ms before the release no longer moves the selected line ranges of the closed window. A closed window has no watchers, so later changes never moved them either. Source: a review finding.
- Decision: the three subscription loops stay separate, although they now look alike. A shared helper would hide where the view model is held, and that is the point of this change. Source: a review finding.
- Not proven here: how much memory the app gets back after a close. The debug app shows that, with a large folder, in a comparison with build 91.
