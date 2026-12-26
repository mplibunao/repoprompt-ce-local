# Follow-up replies in Claude Code (#426)

December 27, 2026. I started from the build 81 candidate, `9f664074d`.

## Why replies took ten seconds

In #426, Claude Code returned three follow-up answers in 0.9 to 1.3 seconds. The app showed them after 10.5 to 11.6 seconds. Each message used the same process. The first connection had already signalled that it was ready, and the first turn had cleared that signal. On every follow-up, `ClaudeIntegratedAgentModeRunner.startRun` waited for another signal before reading the answer. At the ten-second deadline, the lookup found the existing route and the turn continued.

I traced the wait on a reused run to `351e98033`, the distribution's initial snapshot. I couldn't date it any earlier. Upstream `main` at `f6466c64d` still calls `releaseWhenRouted()` before `consumeEvents`. I checked the source on December 27.

## When to wait

I kept the normal lease acquisition because a send can replace the process. After sending, I check that the run still has a route in the same window and tab and that the original event stream is still live. Only then does the runner call `releaseWithoutRoutingWait()`. This covers #426 while keeping the wait for a new process, even when a permission change keeps the run ID as in #562. If the route lookup can't confirm the connection, the runner still waits for it.

## Regression tests

In `RepoPromptTests.ClaudeProviderStartedTurnTests`, I used a recording Claude runtime and observed the routing waiter directly. The tests give the runner a second answer while withholding any new connection signal. They check both the transcript and completion of the turn.

- `testFollowUpOnTheSameProcessPublishesWithoutAnotherRoutingSignal` failed on the original runner. The second turn was waiting for another connection with its answer already queued. I released the waiter at that point so the test didn't have to sleep for ten seconds.
- `testFollowUpAfterAnIdlePermissionChangeWaitsForTheNewProcessToRoute` takes the same steps after changing from Full Access to Require Approval. The fixture still reports the first route as current. The new process's answer must stay out of the transcript until the connection signals.

Both tests passed after the change. The live checks in the pull request measure when a real answer appears on screen and when `agent_run` returns.
