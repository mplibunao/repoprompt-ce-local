# Run ledger: end a run when its Codex process ends

Request: [#416](https://github.com/mplibunao/repoprompt-ce-local/issues/416), the closed connection and the comment about a process that dies, and [#366](https://github.com/mplibunao/repoprompt-ce-local/issues/366) · Plan: `p4-codex-recovery.md`

When a chat's Codex process ends during a run, the run fails at once and says so, instead of showing "Reconnecting…" for five minutes. Items 2 to 4 are pull requests of their own, stacked on the first: the rest of the issue, a sign-in that expires during a run, then #588 and #515.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. A dead process ends its run | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(codex): end a run when its Codex process ends`, `refactor(codex): leave the reconnect to the stall watchdog` |
| 2. One owner for a sign-in recovery | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(codex): finish a sign-in recovery that started in the event stream` |
| 3. Send again only what Codex refused | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(codex): send a first message again only when Codex refused it` |
| 4. A late Codex timeout after a provider switch | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(codex): ignore a late start after the chat left Codex` |

## 1. A dead process ends its run

- Decision: nothing reconnects by itself. Each chat has its own process, so a new one can't go on with the turn, and the next message starts one on the saved thread anyway. Source: approved plan.
- Decision: the interrupted message isn't sent again, because its commands could run twice. Source: approved plan.
- Decision: a chat with an active Codex goal also waits for the next message. A reconnect without a run could let Codex work unseen. Source: approved plan.
- Decision: a question that the process asked closes with it. The code kept the card and started the listener again, but nobody could receive the answer. Source: approved plan.
- Decision: the delayed recovery after "transport closed" is gone. The controller ends its stream right after that error, so the recovery could never act on it. An error notification from Codex with the same words now fails the run like any other error. No case of that is known. Source: approved plan, from reading the code, and review.
- Decision: a process that ends while a message starts Codex is still reported by that send, so the chat shows one error. Source: approved plan.
- Decision: the run fails with the reason `process_crash`, so an agent that waits for it can tell a dead process from an error that Codex reported. Source: review.
- Decision: the ownership checks of #366 moved here from the sign-in pull request. A run now ends while its sign-in refresh is still going on, so the late refresh would more often meet a newer run. Source: review.
- Decision: a process that ends during `/goal` in an idle chat is let go without a failed run, because there is no run to end. Source: review.
- Decision: the error rows that a dying process adds before the message stay, and so does the general reason on a follow-up that goes back to the message box. Both are as on `main`. Source: orchestrator judgment, against two review suggestions.
- Decision: of the two triggers of `attemptCodexRecovery`, only the stall watchdog is left, so its parameters for the other one went too. The test for a reconnect that times out during `/compact` now starts at the watchdog. Source: orchestrator judgment and refactor pass.
- Decision: a caller that says the connection policy is already installed gets no second one. The exception was for the restart that kept a question open. Source: refactor pass.
- Evidence: the 13 affected suites passed (236 tests). `make dev-lint`, `make guardrails` and the product build passed with items 2 to 4 on top. With `main`'s source files at `e32f0cf7b`, both new tests failed. `testCodexProcessEndingFailsItsRunAndTheNextMessageResumesTheThread` failed for a reply, an open question and `/compact`. `testLateSignInRefreshLeavesTheRunThatReplacedItsOwnAlone` sent the second message twice, or ended the second run with "Sign in again."
- Evidence: `testTimedOutReconnectDuringACompactionEndsTheRun` passed with both versions, because it guards the watchdog's reconnect, which stays.
- Not checked yet: the debug app. That run comes before the pull request opens.
- Deferred to [#697](https://github.com/mplibunao/repoprompt-ce-local/issues/697), as on `main`: if the process ends while a follow-up, `/goal` or a reconnect during a run is still preparing Codex, that caller doesn't end the run. The watchdog does after about five minutes, unless a held start or an open question keeps it from acting. Then the run waits for the user.

## 2. One owner for a sign-in recovery

- Decision: a sign-in recovery has a task of its own, which only the end of its run cancels. It ran in the event task, and its own reconnect cancelled that. Source: approved plan.
- Decision: keeping the event task alive through the reconnect, as upstream PR 1560 does, was rejected. Stop couldn't reach that task any more. Source: approved plan.
- Decision: a second failure report from the same connection waits for the running recovery. One from the new connection doesn't, because the run has used its refresh and ends. Source: approved plan.
- Decision: the refresh is counted per run attempt, because the recovery gives the run a new ID. An idle `/goal` has no attempt and is counted by its run ID, as before. Source: approved plan; `/goal` is orchestrator judgment.
- Decision: the end of a run cancels its recovery after the result is saved, because a start that fails inside the recovery ends the run from there. Source: orchestrator judgment.
- Decision: the watchdog's own reconnect no longer cancels the watchdog, because nothing else would end that run. A question that Codex asks meanwhile still cancels it, as on `main`. Source: orchestrator judgment.
- Decision: a follow-up typed or steered while the sign-in is refreshed is turned away and goes back to its sender. It took the place of the message that still had to go out again, so neither run nor message survived. Source: review.
- Decision: the watchdog covers the message that goes out again, because Codex can leave that request unanswered. If it replaces the connection, it reads the thread and settles the run, and the send that still waits takes its result. Source: two reviews.
- Decision: Stop forgets the message for good. If the sign-in expires during a later `/compact`, the recovery would send it again. On `main` that recovery cancelled itself first. Source: refactor pass.
- Decision: `CodexAgentModeCoordinator.stop()` doesn't cancel recoveries, although the plan listed its cleanup function, and it leaves the watchdogs alone too. It also runs when the Agent Mode view disappears, and the runs go on then. On `main` that took the watchdog from every silent run, not only from a recovery. Signing out, closing the window and switching the workspace end each run themselves. Source: two reviews.
- Decision: a watchdog that is cancelled in the middle of its reconnect starts a new one if its run goes on, as `main` did. Without that, the run could keep its new connection and have nobody to end it. Source: review.
- Decision: the message counts as delivered after such a watchdog only if a turn runs on the new connection, or the run has completed. If the read fails and Codex hasn't reported a turn or a completion, the recovery fails the run. The send reported success before, and a handoff that went with the message was lost. Source: review.
- Decision: a recovery checks before each step that its chat is still in its tab. An archive of several chats takes them all out first and then ends their runs one by one, so a chat could send its message again after it was archived. Source: review.
- Decision: a send keeps its own link to the recovery of its message. The first request can fail long after the message went out again, and that late answer took the run away from the attempt that was still going. Source: review.
- Decision: the message goes out again only in its own conversation. If the chat is reopened during the refresh and its history is missing, the reopening can start a new conversation. The run then fails with an error. Source: review.
- Decision: closing the hook review that such a message waits for ends the run as cancelled, like a normal send. Source: review.
- Evidence: the 13 affected suites passed (242 tests), and so did `make dev-lint`. `make guardrails` and the product build passed with items 3 and 4 on top. On the commit before, the new tests failed: the message never went out again when the failure came from the event stream, and a stopped message went out a second time during `/compact`.
- Evidence: each protection was switched off once, and its test failed each time: the cancel at the end of a run, the watchdog's marker, the exception for a changed setting, Stop forgetting the message, the check for the new connection, the refused follow-up, the send that waits for a running recovery, `stop()` leaving recoveries and watchdogs alone, the result that stays after the recovery has ended, the check for the conversation, the send that waits for the watchdog, the check that the chat is still in its tab, and the check for a turn after an unanswered message. The new watchdog after a cancelled one was switched off together with `stop()` leaving watchdogs alone, because no test reaches it otherwise. The stalled compaction then never ended.
- Evidence: on the code that the outside reviews read, the four tests for their findings failed. The run was given up when the first request failed late, a hidden view left an unanswered message without a watchdog, the message went into another conversation, and a stalled compaction never ended. On the code of their second reading, an archived chat sent its message again, and an unreadable thread counted as delivery.
- Not covered by a test: closing the hook review that a resend waits for, and a sign-in recovery that starts after a watchdog was stopped in the middle of its reconnect. Both were checked only by reading the code.
- Not checked yet: the debug app. That run comes before the pull request opens.

## 3. Send again only what Codex refused

- Decision: a message counts as refused only when Codex answered its request with an error. After a timeout or a process exit, Codex may have acted on it. Source: approved plan.
- Decision: a message whose delivery is unknown stays in the chat with "Codex may have received this message.", as on `main`. The issue's comment asked for it to go back to the message box, but text there invites the second send. Source: coordinator's ruling on the plan.
- Decision: a refused first message goes back to the message box when it isn't sent again, also when Codex refuses it twice or Stop comes during the refresh. Source: approved plan and review.
- Decision: Stop doesn't wait for the sign-in refresh, which can take minutes when a sign-in is open. The refresh goes on, because other chats can share it. Source: review.
- Decision: the client marks an error that Codex sent, and only that counts as a refusal. The text decided before, so a refusal that mentioned a timeout of Codex's own didn't count. Source: review.
- Decision: if the connection is lost while the app answers a request from Codex, the controller reports only the end of the connection. The error it added before quoted the process's last output, and a sign-in text there sent the message again. Source: review.
- Deferred to [#731](https://github.com/mplibunao/repoprompt-ce-local/issues/731): if an agent sent the message and the run is stopped during the refresh, the refused text lands in the user's message box. `main` already does that when an agent's start is stopped before its message goes out.
- Limit, as on `main`: if the event stream starts the recovery and Codex's refusal of the first request arrives after the connection was replaced, that refusal isn't counted. If Codex refuses the message again, it stays in the chat with "Codex may have received this message." Source: review.
- Limit: a process can exit just before the message is written. The error is the same as for one that exits afterwards, so that message isn't sent again either. Source: review.
- Evidence: the 13 affected suites passed (245 tests). On the commit before, a message went out twice after the process had exited, a refused message stayed in the chat with the wrong notice, and Stop waited for the refresh. Without the rule for a refused resend, its case failed. With the refusal decided by the text, a refusal that mentioned a timeout wasn't sent again. With the failed reply reported as an error, the message went out twice.
- Not checked yet: the debug app. That run comes before the pull request opens.

## 4. A late Codex timeout after a provider switch

- Decision: the provider check covers `/compact` too, because it shows the same error. Source: orchestrator judgment.
- Decision: `/goal <objective>` adds its row to the chat before Codex starts, so a chat that leaves Codex first now says that the goal has no effect. The badge on the row describes the objective and no longer says that the message set a goal, because the badge is there before Codex answers. Source: review; the wording is orchestrator judgment.
- Decision: `/goal` gives an idle chat its run state back when it ends, also after a sign-in refresh replaced its progress text. `main` leaves that chat shown as running. Source: review.
- Decision: switching away and back to Codex before the timeout still shows the old error. It takes two switches during one start, so it isn't worth another check. Source: orchestrator judgment, against a review suggestion.
- Limit, as on `main`: if the chat switches while it is still loading, before the command looks at the provider, the command's error row still lands in the other provider's chat. Source: review.
- Evidence: the 13 affected suites passed (248 tests), and so did `make dev-lint`, `make guardrails` and the product build. On the commit before, `/goal` and `/compact` both left the timeout in the chat and marked it for a reconnect. Without the two later changes, the goal's row had no outcome, and the idle chat kept its running state.
- Not checked in the debug app: the timeout takes two minutes and a Codex that doesn't answer.
