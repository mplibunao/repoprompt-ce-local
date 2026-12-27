# Run ledger: a closed window stops its file watchers

Request: issue #581

| Item | Outcome | Commit |
| --- | --- | --- |
| A closing window stops the watchers of its folders | done | `fix(workspaces): stop a closed window's file watchers` |

A file watcher is the FSEvents stream that reports changes in a folder. macOS lets one process start 512. A closed window left its watchers running, because `WindowState.tearDown` returns before it unloads the folders. That return is on purpose: changing what the views show during a close can crash SwiftUI.

## Decisions

- The window's `WorkspaceFileContextStore` stops the watchers, and the folders stay loaded. Unloading them would send the view model an event that changes the file tree. Source: the request.
- The store remembers that its window has closed (`isWindowClosed`), and from then on it doesn't start a watcher. Stopping each watcher once isn't enough, because a folder that is still loading would start its watcher after the close. Source: my own judgment. `testAFolderStillLoadingAtTheCloseStartsNoWatcher` fails without it.
- A start that the close interrupts ends without an error. With an error, `loadFolder` unloads the folder and publishes a load failure, which is the kind of change the close must avoid. Source: the request, which rules out changes to observed state. The same test covers it.
- The store stops all folders at the same time. Stopping one also waits until its last changes are applied, and a stuck folder must not leave the others running. Source: my own judgment.
- The stop comes after the window's agent runs, Context Builder runs and MCP server have ended, because they still read files. Source: my own judgment.
- Quitting is unchanged. `tearDown` returns before this step when the app quits. Source: the request.

## Findings

- The issue says that a running watcher keeps its folder's `FileSystemService` alive. The watcher refers to the service weakly, and a service that is freed stops its watcher. After a close the window is freed, but its store isn't: `subscribeToWorkspaceStoreDeltaEvents` and `subscribeToCodemapMarkerReadinessUpdates` in `WorkspaceFilesViewModel` keep the view model for as long as the store sends events, and the view model keeps the store. The file list of a closed window stays in memory until the app quits. This run doesn't change that.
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
- Not checked in the running app yet.
