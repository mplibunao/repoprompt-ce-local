# Quit waits for Cursor's model check

Fixes #469

| Item | Outcome | Commit |
| --- | --- | --- |
| A cancelled check stops its Cursor process | done | `fix(cursor): end the model check before the app quits` |
| The quit waits for running checks, for at most two seconds | done | same |

RepoPrompt CE starts `cursor-agent` to read Cursor's model list: every five minutes, when it looks for a saved connection, and for **Test Connection** in Settings. Quitting cancelled the first two and went on. It didn't know about the third.

Cancelling didn't stop anything either. A request to Cursor waits for the answer or for its 30-second timeout, even after its task is cancelled. The code that ends the process runs after that, and by then the app was gone.

- `CursorACPControllerModelDiscoveryClient` stops waiting as soon as the check is cancelled, and shuts the controller down. The controller sends SIGTERM to Cursor's process group and SIGKILL 0.2 seconds later. Both times are the ones it already uses during a quit.
- `CursorACPModelPollingService` keeps a list of the running checks, **Test Connection** included. `shutdown()` cancels them and waits until they end. The quit already waited for `shutdown()`.
- The wait ends after two seconds. The kill comes well before that, so only a check without a Cursor process can reach the limit, such as one that's still reading the shell environment.
- `ACPAgentSessionController` no longer starts a process if something shut it down while it read the shell environment. It also sends no requests while it closes. Every agent that uses the Agent Client Protocol (ACP) runs through this class.

**Tests:** `testShutdownEndsTheCursorProcessOfARunningCheck` uses a fake Cursor that ignores the end of its input and SIGTERM. On the old code it failed: the process outlived the shutdown, both for model polling and for **Test Connection**. XCTest listed only the first failure, so I also ran it with only **Test Connection** broken, and it failed there too. `testShutdownGoesOnWithoutAStuckCheckAtItsLimit` failed when I took the limit away.

With the change, the fake process was gone 0.27 to 0.28 seconds after the shutdown began. The 261 tests of the ACP, Cursor and Grok Build suites pass, and so do lint and the app build. I haven't tested a quit of the real app with the real Cursor yet.

**Checked once, without a test:** the shutdown while the controller reads the shell environment. I held that step for a second in a temporary build. Without the new check, a Cursor process started after the shutdown. With it, none did. A test would need a new hook in the app code.

**Same pattern elsewhere:** `GrokBuildACPModelPollingService` and `OpenCodeACPModelPollingService` also cancel at a quit without waiting. I left them alone. Upstream's Cursor service still doesn't wait either, as of its commit `f9144ef72`.
