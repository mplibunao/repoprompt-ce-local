# An unreadable chat in the Oracle pill

| Item | Outcome | Commit |
| --- | --- | --- |
| Keep the other Oracle answers available (#593) | Fixed | `fix(agent-mode): keep Oracle answers open when a chat is unreadable` |

In `AgentOraclePillRoutingTests` I saved the first of three chats in a temporary workspace. I removed its file while the list still showed it. The pill failed to open the group, and a failed switch gave no indication of which chat was missing.

I open the first readable chat in the same group. A failed switch keeps the answer I was reading. I use the existing chat error bubble to name the Oracle. A newer click or a workspace reload discards the pending error.

The test opened Oracle 2, cleared the error on a switch to Oracle 3 and kept that answer open when I picked the missing chat again. All 41 tests in the pill and tool card routing suites passed.
