# Run ledger: keep "Interview first" for my own message

Request: #517 · Plan: none

"Interview first" is one switch per window. If an agent started another chat in the window before I sent my first message, the agent's message got the interview instructions and turned the switch off.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. An agent's message leaves the switch alone | done | none, written by the builder | `fix(agent-mode): keep "Interview first" for my own message` |

## 1. An agent's message leaves the switch alone

- Decision: a message that comes through MCP doesn't get the instructions and leaves the switch on. That covers a start, a steer and a native command, because all of them reach `submitPreparedUserTurn` with the same origin. Source: request.
- Decision: the switch stays one per window. If I turn it on in one new chat and send from another, that other message gets the instructions, as before. Source: builder's judgment.
- Evidence: without the condition, the new test fails: the agent's start turned the switch off, and my own message went out without the instructions. With it, all 161 tests pass in the four suites that cover starts, submissions and steers. Lint and the `RepoPrompt` build pass.
- Deferred: the live check in the debug app.
