# Queued follow-ups arrive whole or come back

Fixes #117 and #118. Builds on [#601](2026-12-27-issue-601-stop-covers-prepared-messages.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| Use one return function for unsent steers and follow-ups | done | `refactor(agent-mode): return unsent messages through one function` |
| Deliver a follow-up whole, or give it back | done | `fix(agent-mode): keep queued follow-ups whole` |

A follow-up is a message that the agent can't take yet, for example while an approval is open. It waits in the chat's queue until the run completes. Claude, OpenCode, Cursor and Grok Build chats share this queue. Codex chats have their own, which [#580](2026-12-27-issue-580-stop-cancels-waiting-messages.md) covers.

## Decisions

- **A queue entry holds whole messages.** Each one keeps its text, images, tagged files, workflow and origin. Before, it had the text and the IDs of the chat rows but no files, so the agent never got them.
- **A follow-up that won't run goes back to the message box.** This answers the open question in #118 about a failed run. Sending it after the failure could put it out of context. The chat keeps a copy marked as not sent. Once a follow-up's own run has begun, it isn't returned, even if the agent's process then fails to start. Its row stays in the chat with the error.
- **Messages that return together keep the order I sent them in.** Steers, which are messages sent into a running turn, wait in queues of their own, so the chat rows tell which message came first. A steer that was being sent when I pressed Stop can come back later, above the others.
- **A message sent through `agent_run` stays out of the message box.** Its caller is told that it wasn't delivered. Steers to Claude already worked this way. From reading the code, the caller's note can be missing in two rare cases: Stop comes just as an OpenCode, Cursor or Grok Build steer starts as a follow-up, or a steer comes back after the run's result was published.
- **A steer that the app wrote to the agent isn't returned,** even if the agent answers it with an error. For OpenCode, Cursor and Grok Build, the app waits for the end of the turn before a send counts as finished. Stop during a steer's own turn made the send look failed, and the steer was queued again. `ACPAgentSessionController` now records whether it wrote the message.
- **When a run fails, is stopped or can't start a follow-up, the queue returns before the run's end is recorded.** The end is attached to the chat's last user message, so the rows of unsent messages have to be gone by then. If a completed run's result is rejected, the queue returns after its end is recorded.

Upstream PR 2182 keeps the files of a queued message too. It rests on a message queue this repository doesn't have, so I took only the idea.

## Review

I skipped the Context Builder plan and reviews for this run. One agent wrote the change from an accepted plan, and I reviewed its whole diff. In that review I found that the change returned a steer the agent already had. The first version of the fix could have kept a run from ending, when a steer's own turn failed while more steers waited. The app now stops sending steers in that case. That guard has no test, because the simulated agent can't answer a message with an error.

## Evidence

On the old code, 11 new or changed tests failed: a delivered follow-up had no image or tagged file, a stopped or failed run left the message looking sent, and a steer the agent already had was queued again. With the change, all 574 tests in the 23 affected suites passed, along with formatting, lint and the app build. The first commit alone passed the 164 tests of the five suites closest to the change.

#460, which saves the message box with the chat, wasn't merged yet. I merged both changes locally, and the 217 tests of six suites passed. A throwaway test closed the window right after Stop, and also while a follow-up waited. After reopening, the message was in the message box with its tagged file, and the chat had no sent row for it.

I haven't run this in the debug app yet.
