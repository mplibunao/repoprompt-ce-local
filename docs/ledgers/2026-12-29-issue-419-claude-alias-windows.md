# The context window behind Sonnet, Opus and Haiku Latest

In #419, 150,000 tokens looked like 75% of the window even when the alias meant a model with room for a million tokens.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Resolve the three aliases | done | Gemini Neon and Codex | `fix(models): look up the context window behind each Claude alias` |

## 1. Resolve the three aliases

- As requested in #419, the indicator and the detailed model options use the window of the model Claude Code names in `initialize`. If the catalog has no window for it, as with Haiku 5.5, the indicator waits for a usage report. A window from the chat takes precedence.
- A cached name doesn't confirm the window. The first report after launch updates the window in the indicator without replaying an older file selection. The indicator also respects the limit set for automatic compaction. Only a verified capacity can rule out a token count. This keeps the existing compaction and usage rules.
- On `ef8b04ac3`, the three aliases gave 200,000 even before a report. With the change, `ClaudeDiscoveredModelTests` found a million for Sonnet and Opus 5.6 and 200,000 for the older 4.x targets. Haiku had no known window. The test now uses a made-up version outside the catalog. A supplied 250,000 replaced the catalog value. All ten tests in `ClaudeContextWindowResolutionTests` passed.
- The debug app still needs a check of the indicator and `app_settings`.
