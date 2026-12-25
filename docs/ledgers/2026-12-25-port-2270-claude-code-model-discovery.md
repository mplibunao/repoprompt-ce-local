# Run ledger: port of upstream PR 2270, Claude Code model discovery

Request: upstream PR 2270 (commit `2a3f7dd2d`) · Plan: a local deep plan, not committed

Make Claude Opus 5.6 and Claude Sonnet 5.6 selectable by name, with their effort levels, in Agent Mode and for the Oracle, and list newer Claude models once a native Claude Code session reports them.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Opus 5.6 and Sonnet 5.6 as named models | done | engineer · Orchestrate 1/4: Opus 5.6 and Sonnet 5.6 named models | `feat(models): add Claude Opus 5.6 and Sonnet 5.6 to the Claude Code catalogs` |
| 2. Parser and store for the reported model list, not yet fed | pending | | |
| 3. Agent Mode and Oracle catalogs, saved model IDs, and the strict MCP check | pending | | |
| 4. Effort filters, refresh, and feeding the store | pending | | |
| 5. Review against upstream, live checks, and pull request | pending | | |

## 1. Opus 5.6 and Sonnet 5.6 as named models

- Decision: both models are built-in entries in the provider package catalog, `AgentModel`, the adapter's XHigh set, and the Oracle's Claude Code catalog, with a 1M context window and the efforts Low to Max. Each sits directly after its family's Latest alias. Source: approved plan.
- Decision: Sonnet 5.6 is built in although upstream leaves it to discovery. Discovery alone would hide it until the first native Claude Code session reports it, and MCP requests for it would be refused until then. Source: approved plan.
- Decision: Haiku 5.5 isn't built in. It appears when Claude Code reports it. Source: approved plan.
- Decision: no default, role recommendation, or alias target moves, and the direct Anthropic and OpenRouter catalogs don't change. Source: approved plan.
- Evidence: `ClaudeCompatibleRuntimeSupportTests/testProviderCatalogDefaultsExposeStableRawValues`, `ClaudeCompatiblePluginBridgeTests/testClaudeCodeCatalogKeepsAgentAndChatPinnedModelsConsistent`, and `ModelPickerStringOrderingTests/testClaudeCodePickerExposesOpus55WithSupportedEfforts` pass (1 test each). `make dev-format` left every file unchanged, and `make dev-lint` passes.
- Review: the agent's own review found nothing to fix. Refactor gate: no changes.
- Deferred: the adapter's `claudeXHighEligibleBaseRaws` repeats what the package's `supportsXHigh` already says, so each new model needs both edits. The refactor review proposed deriving one from the other. This port doesn't need it, and the bridge test fails when the set misses a model.
