# Run ledger for #483

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| A saved chat continues its own conversation | Implemented and tested locally | Codex | `e6a2d7f6c` |
| A saved chat keeps its conversation ID | Implemented and tested locally | Codex | `fix(agent-mode): keep the saved chat's conversation ID` |

## Opening a saved chat

- The request puts the change in `installPersistentSessionBinding`. The tab releases its provider process once it accepts a change of chat. Opening the same chat leaves the process running.
- Codex still saves an idle chat. When the tab changes chats, the saved chat supplies the thread ID.
- Claude and providers that use the Agent Client Protocol (ACP) use the conversation ID in the saved chat.
- The first three tests failed on `ef8b04ac3`. With the change, all 283 tests in six suites passed. After the rebase onto build 89, the same six suites passed all 290 tests.

## Saved conversation IDs

- Claude and ACP check the tab's link before they store a conversation ID.
- The tests check the saved ID for each provider. The Codex tests cover starting a thread, resuming one and reopening the same chat.
- The tests use simulated Codex and Claude processes and a scripted ACP process. The debug app check is pending.
