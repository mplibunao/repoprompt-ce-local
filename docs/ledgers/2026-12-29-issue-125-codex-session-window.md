# The context window for GPT-6 Sol and Luna

In #125 the indicator assumed a window of 1,050,000 tokens for all ten effort choices. A chat with a 272,000-token window looked as if it had almost four times as much room.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Wait for the session window | done | Gemini Neon and Codex | `fix(models): wait for Codex to report the GPT-6 Sol and Luna window` |

## 1. Wait for the session window

- #125 allows an unknown window. The schema for `model/list` in Codex 0.177.3 has no window field. The indicator can use `modelContextWindow` from the session's usage report. Until then it shows a token count without a percentage, and the model options omit the window.
- On `ef8b04ac3`, both checks in `AgentModelCatalogModelRefreshTests` found 1,050,000. With the change, the catalog leaves all ten windows unknown and the indicator uses 272,000 when the test supplies that value for Sol High and Luna Low. All 15 tests in the suite passed.
- The debug app still needs a live Codex check.
