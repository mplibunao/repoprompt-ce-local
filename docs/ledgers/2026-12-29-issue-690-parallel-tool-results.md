# Run ledger for #690 · Match results to parallel calls

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Match a result in the active turn | Implemented | One builder | `fix(agent-mode): match parallel tool results to their calls` |

## 1. Match a result in the active turn

- #690 covers the default handler. A known ID updates its row anywhere in the active turn. A new ID can finish only a pending call of the same name without an ID. A result without an ID takes the last pending call by name. If nothing matches, the result gets its own row.
- Review found that Claude Code can start a new output segment while a command is running. An interrupt can move the start past the command. Only the two searches by name start at Claude's latest output segment. The ID lookup can still find the command.
- Upstream PR 2299 (`201ca556c`) starts all three searches at the later of two points, the beginning of the attempt or the beginning of the provider's latest segment. Here Claude sets the output start when an attempt begins and can move it forward. For a known ID, the app searches the entire active turn even if Claude starts a new attempt within it. ACP and the headless runner use the active turn alone, even for a new attempt in the same turn.
- Upstream also sends results through the Codex command handler. Here that second write lost the ID and added a Bash row without a command when the result lacked arguments. I removed it from the default handler because the native Codex coordinator already handles its commands.
- Claude Code, GLM and `kimiCode` reuse a supplied tool use ID. OpenCode, Cursor and Grok Build derive the same ID from the same `toolCallId`. I checked the adapters in code. Each ACP update missing that field gets a fresh ID and can add a row. A late result whose ID belongs to an earlier turn gets its own row if there is no eligible pending call in the current turn.
- ACP handles RepoPrompt tools separately. The provider and the MCP tracker can give one call different IDs. #691 covers that case.

## Verification

On `ef8b04ac3`, the first test got `second, first, second` for two Bash calls, and the other showed that a repeated result completed a call with a different ID. After the first fix on `e32f0cf7b`, the rows showed `first, second` and the repeated result updated only the row with its ID.

Before review, 94 tests in `ClaudeNativeTurnCorrelationTests`, `AgentToolCorrelationIndexTests` and `ClaudeProviderStartedTurnTests` passed, as did formatting, lint and the RepoPrompt build. After review, all 97 tests passed. Each of the three new tests failed when I disabled the check it covered. Restricting known IDs to the latest output segment put a result on an extra row. When I let the app search earlier turns by name, a result with a new ID completed an older call in one test and a result without an ID did the same in the other. I didn't run the full suite or check the cards in the debug app.
