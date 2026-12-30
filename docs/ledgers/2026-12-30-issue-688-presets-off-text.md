# Run ledger: what MCP asks with the Oracle presets off

Request: #688 · Plan: kept locally, accepted before the work started

With the Oracle Model Presets off, three views said that MCP tools use the current oracle model only. A new chat also asks the additional Oracles. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The text | done | engineer · Orchestrate 1/1 (#688): what MCP asks with the presets off | `fix(settings): say which Oracles MCP asks with the presets off` |

## 1. The text

- Decision: the server popover, Settings > MCP Server and Settings > Chat show one sentence from one constant, and it doesn't depend on the settings. Source: approved plan.
- Decision: the sentence says "by default", because a caller can ask for fewer Oracles, and "for new chats", because a saved group keeps its Oracles. Source: approved plan.
- Decision: there is no test, because it could only repeat the sentence. `MCPOracleCompletionPolicyTests` covers which Oracles are asked. Source: approved plan.
- Decision: nothing to refactor. The three places use two fonts, so a shared view for one sentence would need a parameter. The constant stays on the view that all three open with their Manage button. Source: refactor analysis.
- Evidence: in the debug app, the sentence is complete in all three views, also in the narrowest Settings window and with the largest text. A new chat asked both Oracles with the additional one on, and only the primary with it off.
- Evidence: all 405 tests in 16 suites pass on build 90, together with the other five Oracle fixes of this stack, and the product builds.
- Review: two Oracles reviewed the change once and found no problem in the code. They checked the sentence against the code that chooses the Oracles.
- Known limit: `context_builder` for a workspace that isn't active in the window asks only the primary Oracle, and its reply says so. Source: review finding.
- Known limit: with the presets on but none defined, the three views still name one model, although a new chat asks the additional Oracles, too. The tooltip about `list_models` leaves them out as well.
