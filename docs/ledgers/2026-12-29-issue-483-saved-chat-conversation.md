# Run ledger for #483

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| A saved chat continues its own conversation | Implemented and tested locally | Codex | `fix(agent-mode): let a saved chat continue its own conversation` |

## Opening a saved chat

- The request puts the change in `installPersistentSessionBinding`. The tab releases its provider process once it accepts a change of chat. Opening the same chat leaves the process running.
- Codex still saves an idle chat. When the tab changes chats, the saved chat supplies the thread ID.
- Claude and providers that use the Agent Client Protocol (ACP) use the conversation ID in the saved chat.
- All three new tests fail on `ef8b04ac3`. With the change, all 283 tests in six suites passed, as did lint and the `RepoPrompt` build. The tests use simulated Codex and Claude processes and a scripted ACP process. The debug app check is pending.
