# Queued follow-ups arrive whole or come back

Fixes #117 and #118. Builds on [#601](2026-12-27-issue-601-stop-covers-prepared-messages.md) and [#460](2026-12-27-issue-460-keep-unsent-messages.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| Use one return function for unsent steers and follow-ups | done | `refactor(agent-mode): return unsent messages through one function` |
| Deliver a follow-up whole, or give it back | done | `fix(agent-mode): keep queued follow-ups whole` |
| Give waiting messages back before a chat is dropped | done | `fix(agent-mode): return waiting messages before a chat is dropped` |
| Keep the last line break of a saved text | done | `fix(agent-mode): keep the last line break of an unsent message` |
| Remove what the change left behind | done | `refactor(agent-mode): keep a Claude steer's message in one place` |

A follow-up is a message that the agent can't take yet, for example while an approval is open. It waits in the chat's queue until the run completes. Claude, OpenCode, Cursor and Grok Build chats share this queue. Codex chats have their own, which [#580](2026-12-27-issue-580-stop-cancels-waiting-messages.md) covers.

## Decisions

- **A queue entry holds whole messages.** Each one keeps its text, images, tagged files, workflow and origin. Before, it had the text and the IDs of the chat rows but no files, so the agent never got them.
- **A follow-up that won't run goes back to the message box.** This answers the open question in #118 about a failed run. Sending it after the failure could put it out of context. The chat keeps a copy marked as not sent. Once a follow-up's own run has begun, it isn't returned, even if the agent's process then fails to start. Its row stays in the chat with the error.
- **Messages that return together keep the order I sent them in.** Steers, which are messages sent into a running turn, wait in queues of their own, so the chat rows tell which message came first. A steer that the app was writing to Claude Code when I pressed Stop can come back later, above the others. The same happens to a follow-up when a completed run's result is rejected. I left that order alone, because the ending is rare and loses nothing.
- **A message sent through `agent_run` stays out of the message box.** Its caller is told that it wasn't delivered. Steers to Claude already worked this way. From reading the code, the note can be missing in rare cases: Stop comes just as an OpenCode, Cursor or Grok Build steer starts as a follow-up, or a steer comes back after the run's result was published. It's also missing when the window closes, or when I archive the chat or switch the workspace while the follow-up's own start is pending. The chat then has no trace of the message.
- **A steer that the app wrote to the agent isn't returned,** even if the agent answers it with an error. For OpenCode, Cursor and Grok Build, the app waits for the end of the turn before a send counts as finished. Stop during a steer's own turn made the send look failed, and the steer was queued again. `ACPAgentSessionController` now records whether it wrote the message.
- **When a run fails, is stopped or can't start a follow-up, the queue returns before the run's end is recorded.** The end is attached to the chat's last user message, so the rows of unsent messages have to be gone by then. If a completed run's result is rejected, the queue returns after its end is recorded.
- **Archiving, a workspace switch and a window close return what waits in the step that drops the chat.** All three go through `writeBeforeDrop`, which now returns the messages and then copies the chat. #460 saves the message box in that copy. Archiving saves the chat once before, but that save can still fail and leave the run going, so it returns nothing. An archive stops the run after the drop, as before. A switch and a close stop it first. Codex isn't covered here. #636 adds it.
- **A steer for OpenCode, Cursor or Grok Build stays queued until right before the app writes it.** The app first interrupts the running turn, which can take 15 seconds. Before, the steer had left the queue by then, and archiving the chat at that moment lost it. A short moment remains between leaving the queue and the write. If I drop the chat then and the write fails, the steer is lost and still looks sent.

Upstream PR 2182 keeps the files of a queued message too. It rests on a message queue this repository doesn't have, so I took only the idea.

## Review

I skipped the Context Builder plan and reviews for this run. One agent wrote the first two commits from an accepted plan, and I reviewed their whole diff. I wrote the third commit, and that agent reviewed it.

My review found that the change returned a steer the agent already had. The first version of the fix could have kept a run from ending, when a steer's own turn failed while more steers waited. The app now stops sending steers in that case. That guard has no test, because the simulated agent can't answer a message with an error.

The agent's review found that text I had only typed came back twice after an archive. The editor still had it while the chat loaded, and the load put the whole saved text above it. The load now adds only the lines that are missing.

A later review pointed out that the same text typed again while the chat loads looks like the editor's copy. I left it, because equal text at that moment is almost always the editor's copy, and a doubled draft is worse than a repeat that shows once. It also found that a saved text lost its last line break when the message box was empty, which is fixed.

A separate cleanup pass over the whole diff found six leftovers, and the last commit removes them without changing behavior. The queued Claude steer had its message in it twice. A restoration strategy with one case left, a field nobody read, and names and comments that spoke only of Claude or of steers were still there. The commit also deletes a test assertion that compared the strategy with its only case.

## Evidence

Eleven new or changed tests failed on the code before this change: a delivered follow-up had no image or tagged file, a stopped or failed run left the message looking sent, and a steer the agent already had was queued again. Two more failed on the first two commits: an archived chat kept a waiting message as a sent one, and so did a workspace switch and a window close while a follow-up's own start was pending. With all three commits, the 990 tests in the 47 affected suites passed, along with formatting, lint and the app build. The first commit alone passed the 164 tests of the five suites closest to it.

One table test archives the chat, switches the workspace and closes the window, each time with a chat marked as running and with a follow-up whose own start is pending. It finds the text, the image and the tagged file once in the saved chat's message box, above newer typing. After reopening, the text is there once and no row looks sent.

After those runs I changed how a reopened chat merges its saved text with what the editor still shows, and ran nine of the suites again. Their 326 tests passed. Two of them failed before that correction.

The line break had its own test input, which failed before the fix. All 48 tests of that suite passed with it.

After the cleanup and a rebase onto the `main` of build 86, the 313 tests in the seven suites closest to the change passed, along with formatting and lint.

I haven't run this in the debug app yet.
