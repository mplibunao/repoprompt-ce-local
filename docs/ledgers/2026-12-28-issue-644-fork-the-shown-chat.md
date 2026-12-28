# Run ledger: fork the chat that is shown

Request: #644 · Plan: `plan.md` for #644, a local working file

The fork button in the Oracle popover must fork the chat it belongs to. This is the second half of the fix in upstream PR 2177. #639 has the first half, for the delete button.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Fork the shown chat | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(oracle): fork the chat that shows the message` |

## 1. Fork the shown chat

- Decision: the button forks the shown chat. Upstream hides it in every chat that isn't the active one. Since #639 each message knows its chat, so passing it on is the smaller change, and the delete button already works in every shown chat. Source: approved plan.
- Decision: a fork of a chat that isn't active leaves the one-time skip of the active chat's save alone, because that skip belongs to the active chat. Source: orchestrator judgment.
- Decision: a fork still copies the message IDs of its original. That's #645. Source: request.
- Evidence: with the old lookup in the active chat, the new test's second fork came from the active chat, and the third click didn't make a fork. If only the name comes from the active chat, the test fails too. With the change, all 192 tests pass in the eight suites closest to it, and lint and the `RepoPrompt` build pass.
- Deferred: the live check in the debug app.
