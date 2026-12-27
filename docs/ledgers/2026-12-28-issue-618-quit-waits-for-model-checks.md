# Quit waits for every model check

Fixes #618

| Item | Outcome | Commit |
| --- | --- | --- |
| A cancelled Grok Build or OpenCode check stops its CLI process | done | `fix(providers): end every model check before the app quits` |
| The quit waits for all three services at once, for at most two seconds | done | same |
| Cursor, Grok Build and OpenCode share the code | done | same |

The app starts a provider's CLI for a few seconds to read its model list. [The ledger for #469](2026-12-28-issue-469-quit-waits-for-cursor-check.md) explains why such a process could outlive the app and how the Cursor check was repaired. Grok Build and OpenCode had the same fault.

- `ACPModelCheckRunner` keeps the running checks of one service. Its `shutdown()` cancels them and waits until their processes have ended, for at most two seconds.
- `runThenShutDown`, on `ACPAgentSessionController`, stops waiting for the CLI's answer as soon as a check is cancelled, and shuts the controller down.
- `WindowStatesManager` now shuts the three services down at the same time. One after the other, three stuck checks could have held the quit for six seconds.

I moved the code out of the Cursor service because that's shorter. The three services lose 46 lines together, and the new file has 66. A copy would have added about 40 lines to each of the other two.

An OpenCode check that reaches its 30-second limit now stops its process at once too. Before, it waited for the request's own timeout first.

**Tests:** Each test runs a check against a fake CLI that ignores SIGTERM and the end of its input. On the old source, the CLI was still running after the service's shutdown: with Grok Build in model polling and in Test Connection, and with OpenCode. With the change, it has ended by then in all of these cases, and for Cursor too.

Another test checks that a stuck check can't hold the shutdown past its limit. The 269 tests of the provider and model check suites pass, and so do `make dev-lint` and the app build. I didn't run the full test suite.

**Not tested:** that the quit waits for the three services at the same time. The quit uses the shared services with the real CLIs, and a test can't replace them. In a small program outside the app, three stuck checks shut down together in 2.0 seconds.
