# Run ledger: end a run when its Codex process ends

Request: [#416](https://github.com/mplibunao/repoprompt-ce-local/issues/416), the closed connection and the comment about a process that dies, and [#366](https://github.com/mplibunao/repoprompt-ce-local/issues/366) · Plan: `p4-codex-recovery.md`

When a chat's Codex process ends during a run, the run fails at once and says so, instead of showing "Reconnecting…" for five minutes. The rest of the issue, a sign-in that expires during a run, is a separate pull request.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. A dead process ends its run | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(codex): end a run when its Codex process ends`, `refactor(codex): leave the reconnect to the stall watchdog` |

## 1. A dead process ends its run

- Decision: nothing reconnects by itself. Each chat has its own process, so a new one can't go on with the turn, and the next message starts one on the saved thread anyway. Source: approved plan.
- Decision: the interrupted message isn't sent again, because its commands could run twice. Source: approved plan.
- Decision: a chat with an active Codex goal also waits for the next message. A reconnect without a run could let Codex work unseen. Source: approved plan.
- Decision: a question that the process asked closes with it. The code kept the card and started the listener again, but nobody could receive the answer. Source: approved plan.
- Decision: the delayed recovery after "transport closed" is gone. The controller ends its stream right after that error, so the recovery could never act. Source: approved plan, from reading the code.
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
- Deferred to [#697](https://github.com/mplibunao/repoprompt-ce-local/issues/697), as on `main`: if the process ends while a follow-up, `/goal` or a reconnect during a run is still preparing Codex, that caller doesn't end the run. The watchdog does, after five minutes.
