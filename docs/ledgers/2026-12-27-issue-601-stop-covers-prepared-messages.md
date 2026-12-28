# Stop covers a Codex message that is still being prepared

Fixes #601. Continues [#580](2026-12-27-issue-580-stop-cancels-waiting-messages.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| Return a message that is still being prepared | done | `fix(codex): stop messages that are still being prepared` |
| Stop waiting messages when a checkout change stops the run | done | same commit |

When a message joins an active run, its turn comes at once. The app then expands skills and reads tagged files before the Codex runner takes the message. #580 gave each waiting message a stop handler, which returns the message when I press Stop. The app removed that handler as soon as the message got its turn, so a Stop during the preparation missed it and the message started a new run.

I now give the message a stop handler for its preparation too. The app removes it just before the runner takes over, because the runner already cancels a send it holds. The handler does what #580 does for a waiting message. A typed message goes back to the message box with its images and tagged files. An `agent_run` steer gets a cancellation, and the chat shows one error with its text.

A stopped message keeps its turn until its preparation has ended. If the next message started earlier, the rest of the preparation could still change the chat's `agent_run` tracking during the new run.

I don't compare run attempts, because a run can end normally while the next message is being prepared, and that message must still be sent. I tried the comparison in a throwaway build, and `testCodexMessageBeingPreparedIsSentWhenItsRunEndsWithoutAStop` failed.

The Stop button, cancellation by tab ID and a confirmed checkout change now share one function, `stopRun`. Cancellation by tab ID still leaves active MCP tools unmarked, as before. Four other places cancel a run directly: closing a tab, discarding a tab that `agent_run` had just created, shutting down the app and a timed-out wait for my next instruction. I left them alone because I don't press or confirm a Stop in any of them.

With a simulated Codex controller, I held a message in its preparation and pressed Stop. Before the fix it started a run, and its image and tagged file didn't come back. After a confirmed checkout change, a waiting message started a run in the new checkout. Now neither chat starts again, and each message is in the message box once. All 222 tests in the six focused suites passed, along with formatting, lint and the app build. I haven't run this in the debug app yet.
