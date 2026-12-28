# Run ledger: a closed window stops its file watchers

Request: issue #581

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. A closing window stops the watchers of its folders | done | `fix(workspaces): stop a closed window's file watchers` |
| 2. A worktree that finishes loading after the close stops its watcher | done | `fix(workspaces): stop the watcher of a worktree loaded after the close` |

A file watcher is the FSEvents stream that reports changes in a folder. macOS lets one process start 512. A closed window left its watchers running, because `WindowState.tearDown` returns before it unloads the folders. That return is on purpose: changing what the views show during a close can crash SwiftUI.

## Decisions

- The window's `WorkspaceFileContextStore` stops the watchers, and the folders stay loaded. Unloading them would send the view model an event that changes the file tree. Source: the request.
- The store remembers that its window has closed (`isWindowClosed`), and from then on it doesn't start a watcher, except for the seeded worktree roots below. Stopping each watcher once isn't enough, because a folder that is still loading would start its watcher after the close. Source: my own judgment. `testAFolderStillLoadingAtTheCloseStartsNoWatcher` fails without it.
- A start that the close interrupts ends without an error. With an error, `loadFolder` unloads the folder and publishes a load failure, which is the kind of change the close must avoid. Source: the request, which rules out changes to observed state. The same test covers it.
- The store stops all folders at the same time. Stopping one also waits until its last changes are applied, and a stuck folder must not leave the others running. Source: my own judgment.
- The stop comes after the window's agent runs, Context Builder runs and MCP server have ended, because they still read files. Source: my own judgment.
- A seeded worktree root stops its watcher at the end of its commit when the window has closed. An agent start with `worktree_create` prepares such a root from the source folder's file list, and `preparePendingSeededRoot` starts its watcher without asking whether the store still wants one. The close can't stop it either, because the root isn't among the loaded folders yet. The review of item 1 found this case. Source: the review.
- That stop can't come earlier. `finalizeSeededPublication` refuses a root whose watcher isn't running, and the agent start would fail. The watcher of such a root therefore runs from its preparation to its commit, also in a closed window. Source: my own judgment.
- Known limit: when one agent start creates several worktrees, its window closes meanwhile, and a later worktree is refused, the start fails with an error and the earlier worktrees keep their watchers until the app quits. That is rare and costs one watcher per worktree, so I left it. Source: the review, and the coordinator's decision.
- Quitting is unchanged. `tearDown` returns before this step when the app quits. Source: the request.

## Findings

- The issue says that a running watcher keeps its folder's `FileSystemService` alive. The watcher refers to the service weakly, and a service that is freed stops its watcher. After a close the window is freed, but its store isn't: `subscribeToWorkspaceStoreDeltaEvents` and `subscribeToCodemapMarkerReadinessUpdates` in `WorkspaceFilesViewModel` keep the view model for as long as the store sends events, and the view model keeps the store. The file list of a closed window stays in memory until the app quits. Deferred to #610.
- The code after the guard in `tearDown` never runs, because `tearDown` starts with `beginClose()`. This run doesn't change that either.

## Evidence

I opened and closed a window on three Git folders three times in one test process and counted the watchers the process could still start. The fourth folder is the workspace's own `_git_data`.

| | Start | After each of the three closes |
| --- | --- | --- |
| Before | 512 | 508, 504, 500 |
| After | 512 | 512, 512, 512 |

- `WindowCloseFileWatcherTests` failed on both tests without the call and the flag, and on the loading test alone without the quiet end of an interrupted start. Both tests pass with the change.
- An earlier version of the loading test hung without the flag. It held a start that the close was waiting for. Every wait in it now ends after five seconds and names what didn't happen.
- 454 tests in 22 suites that open, close or load windows passed, with formatting, lint and the product build.
- Test windows that never call `tearDown` still leave their watchers running, most of them in `MCPOracleCompletionPolicyTests`, `ContextBuilderFollowUpFinalizationMonitorTests` and `BindContextRoutingAuthorityTests`. #602 cleans those up and stays necessary.
- Item 2 has no committed test. Only the fixture in `WorkspaceSeededPublicationAuthorityRegressionTests` can make a seeded root, and it runs a real `git worktree`. I checked it with a throwaway test on that fixture. Without the change, a worktree that was pending at the close and one prepared after it both kept their watchers. With it, both stopped. In an open window the watcher kept running both times.
- After item 2 and a rebase onto a `main` that includes #602, 294 tests in 11 suites passed, with formatting, lint and the product build.
- Not checked in the running app yet.
