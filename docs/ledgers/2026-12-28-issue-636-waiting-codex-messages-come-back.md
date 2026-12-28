# Waiting Codex messages come back when their chat is dropped

Fixes #636. Builds on [#117](2026-12-28-issue-117-queued-follow-ups-arrive-whole.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| Return what Codex doesn't have before a chat is dropped | done | `fix(codex): return waiting messages before a chat is dropped` |
| Refuse a returned message where its send begins | done | `refactor(codex): refuse a returned message where its send begins` |

A chat is dropped when I archive it, switch the workspace or close its window. All three copy the chat right before that, and #117 made that step return waiting messages for the other agents. Codex keeps its messages in two places of its own. A message waits behind the one that's being handed to Codex, or in a queue for Codex's next turn. The one being handed over waits too, until Codex has started.

## Decisions

- **The same step now returns the Codex messages.** `returnWaitingMessages` calls the handlers and the queue function that Stop uses. Stop doesn't go through this step, because it has to finish the streamed reply between the two.
- **The message being handed over comes back too, if nothing was written yet.** The issue first covered only the ones behind it. But the longest wait is the start of Codex, and the app refuses a second typed message until then. I'm most likely to hit exactly that case, by sending one message and archiving the chat at once. Stop leaves such a message to its send, which returns it a moment later. After a drop there is no chat left to return it to. The gate, which hands out turns to a chat's sends, now keeps the handler until the send has ended.
- **A message that came back can't be written any more.** An archive drops the chat first and stops the run afterward, and the send can still be running in between. The delivery has a new state for this, and every write checks it in the same step. Before, only the missing chat stopped the write.
- **A message whose write has begun stays sent,** as in #117. It's lost and still looks sent if Codex refuses it after the drop, or refused it before because of the sign-in, which the app was still renewing.
- **An otherwise empty chat keeps a copy that says the message wasn't sent.** Without any row, the archive wouldn't list the chat, and I couldn't open it to get the message box back. When the app looks for earlier history to resume in Codex, it skips that copy.
- **Reports about `agent_run` messages stay in the gate until Stop writes them.** If I archived the chat while Stop was still ending the run, they were lost.

## Review

A second agent reviewed the change twice. It found that a new chat whose only messages came back would have vanished from the archive. The copy I added for that would have made Codex resume a thread without a turn. The first version of the main test also released the send too late to catch the race it was for. I fixed these and the smaller findings, apart from the limits in the pull request.

A later review found nothing that blocks the change. It pointed out that the two places where a send begins relied on the missing chat or the ended start to stop a returned message, and they now check for it directly. I left out its other suggestion, about a steer that Codex refuses after the run has ended. Counting such a steer as possibly delivered would keep a window close from returning it after the chat was copied. But Stop ends the run too, and a refused steer has to come back then.

I corrected one mistake myself. When a link opens another chat in the tab, a message whose start was pending would have blocked later starts there. The old chat still shows such a message as sent, as it did before.

## Evidence

I added tests with a simulated Codex, and each of them failed on the code before this change. The main one archives the chat, switches the workspace and closes the window, each time with a message in the queue, behind one that's being prepared, behind one that's about to be written, and waiting for Codex to start. It reads the saved chat afterward. Before, all archive cases failed, and so did a switch or a close while a send was in progress. The others check a message whose write has begun, and `agent_run` messages, also after a Stop.

After an archive, the test lets the interrupted send continue before the app stops the run. Codex got nothing from it.

With both commits on the `main` of build 86, formatting, lint, the app build and all 1021 tests in the 50 affected suites passed. An unrelated test from #274 failed in the first of two runs.

I didn't write a test for two small parts. A run that ends during an archive no longer deletes the image of a returned message. The copy in an otherwise empty chat isn't taken for Codex history.

I haven't run this in the debug app yet.
