# Effort levels for Claude Code aliases

In #420 the Agent Mode and Oracle menus disagreed about Sonnet and Haiku Latest, and `agent_run` refused `claudeCode:sonnet:xhigh`.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Use the reported efforts | done | Gemini Neon and Codex | `fix(models): offer the efforts Claude Code reports for each alias` |

## 1. Use the reported efforts

- #420 calls for both menus to follow `initialize`. The cached list supplies names only. Until Claude reports efforts for the alias or its target, both menus use the built-in choices. An empty list or `supportsEffort: false` removes the effort picker. When an explicit `agent_run` model ID names an unavailable effort, the error lists the alternatives.
- A saved chat, role, or handoff keeps its model when an effort disappears. The composer shows Default if other efforts remain. Context Builder and Oracle presets pass the saved effort through until native Agent Mode reports the model list in this launch. Neither requests the list. Once the report excludes that effort, both omit it.
- On `ef8b04ac3`, the provider test found `XHigh` missing for both aliases. The MCP resolver refused both choices and the Oracle rejected `sonnet:xhigh`. The resolver accepted both choices with the five-level report and refused them with a narrower list. The first report also updates both menus and the indicator while another test chat keeps its reported window.
- The first run passed all 19 tests in `ClaudeDiscoveredModelTests` and all 16 provider tests. The reports came from fixtures. A further case checks both the composer and the launch request for Sonnet with a separate `XHigh` preference. The debug app still needs a live check.
