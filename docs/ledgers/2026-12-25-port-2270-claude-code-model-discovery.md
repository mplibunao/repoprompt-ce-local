# Run ledger: port of upstream PR 2270, Claude Code model discovery

Request: upstream PR 2270 (commit `2a3f7dd2d`) · Plan: a local deep plan, not committed

Make Claude Opus 5.6 and Claude Sonnet 5.6 selectable by name, with their effort levels, in Agent Mode and for the Oracle, and list newer Claude models once a native Claude Code session reports them.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Opus 5.6 and Sonnet 5.6 as named models | done | engineer · Orchestrate 1/4: Opus 5.6 and Sonnet 5.6 named models | `feat(models): add Claude Opus 5.6 and Sonnet 5.6 to the Claude Code catalogs` |
| 2. Parser and store for the reported model list, not yet fed | done | pair · Orchestrate 2/4: model list parser and store | `feat(models): parse and store the model list Claude Code reports` |
| 3. Agent Mode and Oracle catalogs, saved model IDs, and the strict MCP check | done | pair · Orchestrate 3/4: catalogs, saved IDs, strict MCP check | `feat(models): list the Claude models that Claude Code reports` |
| 4. Effort filters, refresh, and feeding the store | done | pair · Orchestrate 4/4: effort filters, refresh, feed the store | `feat(models): discover Claude models from Claude Code sessions` |
| 5. Review against upstream, live checks, and pull request | pending | | |

## 1. Opus 5.6 and Sonnet 5.6 as named models

- Decision: both models are built-in entries in the provider package catalog, `AgentModel`, the adapter's XHigh set, and the Oracle's Claude Code catalog, with a 1M context window and the efforts Low to Max. Each sits directly after its family's Latest alias. Source: approved plan.
- Decision: Sonnet 5.6 is built in although upstream leaves it to discovery. Discovery alone would hide it until the first native Claude Code session reports it, and MCP requests for it would be refused until then. Source: approved plan.
- Decision: Haiku 5.5 isn't built in. It appears when Claude Code reports it. Source: approved plan.
- Decision: no default, role recommendation, or alias target moves, and the direct Anthropic and OpenRouter catalogs don't change. Source: approved plan.
- Evidence: `ClaudeCompatibleRuntimeSupportTests/testProviderCatalogDefaultsExposeStableRawValues`, `ClaudeCompatiblePluginBridgeTests/testClaudeCodeCatalogKeepsAgentAndChatPinnedModelsConsistent`, and `ModelPickerStringOrderingTests/testClaudeCodePickerExposesOpus55WithSupportedEfforts` pass (1 test each). `make dev-format` left every file unchanged, and `make dev-lint` passes.
- Review: the agent's own review found nothing to fix. Refactor gate: no changes.
- Deferred: the adapter's `claudeXHighEligibleBaseRaws` repeats what the package's `supportsXHigh` already says, so each new model needs both edits. The refactor review proposed deriving one from the other. This port doesn't need it, and the bridge test fails when the set misses a model.

## 2. Parser and store for the reported model list, not yet fed

- Decision: the parser (`ClaudeNativeModelList`) is in the provider package, and the store (`ClaudeDiscoveredModelStore`) is in the app. The package owns the Claude protocol and model metadata, and the app owns catalog policy. Efforts are raw strings in the parser because the app's effort type isn't available there. Source: approved plan, following `docs/architecture/provider-plugins.md`.
- Decision: the last usable list wins as a whole. An empty, malformed, or older report changes nothing, and a newer report with the same content still counts as the latest. Source: approved plan.
- Decision: the store holds its value in a `@TaskLocal` class, not upstream's `BoxedTaskLocal`, and announces changes through a Combine publisher, not the Observation framework. The app uses neither, and a class value doesn't need the wrapper. Source: approved plan.
- Decision: the store saves when the new list differs from the saved one. Upstream compares with the list in memory, which can skip a save when a subscriber accepts another report during the notification. Source: review finding.
- Decision: one package function decides which effort names are valid, for both the parser and model IDs with an effort suffix. Source: refactor review.
- Evidence: `ClaudeCompatibleRuntimeSupportTests` (5) and `ClaudeDiscoveredModelTests` (3) pass. `make dev-format` left every file unchanged, and `make dev-lint` passes.
- Review: the agent's review found the skipped save and two IDs with an odd `[1m]` suffix that changed after a save and reload. All three are fixed, and the last round had no findings. The nested-report case has no test, because no subscriber accepts a report.
- Deferred: the effort order exists twice, in `AgentModelCatalog` and `ClaudeCodeAIModelCatalog`. The refactor review proposed one shared order. The store uses the first one, as the plan says, and both hold the same values.

## 3. Agent Mode and Oracle catalogs, saved model IDs, and the strict MCP check

- Decision: discovered models come after the built-in ones, with only the efforts they advertise, and only for native Claude Code. No fallback to a first option can reach one. Source: approved plan.
- Decision: a well-formed saved Claude model ID that the app doesn't know stays valid, with or without a list, even when a newer list drops its effort. Replacing a chosen model with `opus` is worse than keeping one that Claude may refuse. The cost is that a mistyped saved ID is no longer corrected. Source: approved plan.
- Decision: an explicit MCP `model_id` must name a listed model and a listed effort. Role labels and stored role pins skip that check. It is in the same commit as the relaxed validation, so no commit accepts a mistyped `model_id`. Source: approved plan.
- Evidence: `ClaudeDiscoveredModelTests` (7) pass, eight catalog suites pass together (67), and `ClaudeCompatibleRuntimeSupportTests` (5) pass. `make dev-lint` passes.
- Evidence: two deliberate breaks made the tests fail as intended. With the saved-ID check after the effort check, a saved `claude-opus-9-1:xhigh` became `opus`. With the store asked too late, the menu offered efforts the model doesn't list.
- Review: the agent's review led to two test fixes, one of which covers the Context Builder restore path. The reviewer withdrew a finding about two reads of the list in one menu build, because those reads and the update all run on the main actor.
- Deferred: `claudeMenu(for:agentKind:)` defaults `agentKind` to nil, and a caller that leaves it out would get efforts the model doesn't list. All three callers pass it. In `list_agents`, a discovered model with exactly one effort shows its name without the effort, while its `model_id` is right. No model reported so far has only one.
- Deferred: the refactor review proposed three cleanups, and none was made. An Oracle lookup that misses the built-in list converts every discovered model, which is one model today. One Agent Mode list build reads the store twice. The MCP resolver calls the Claude adapter directly, as upstream does.

## 4. Effort filters, refresh, and feeding the store

- Decision: Agent Mode, the headless Context Builder, and the Oracle each drop an effort that the reported list doesn't give the model, only for native Claude Code. The model and the saved selection stay as they are, so an effort that returns to the list works again. Source: approved plan.
- Decision: Agent Mode's filter is in the session controller. Upstream puts it in the launch environment resolver and removes `CLAUDE_CODE_EFFORT_LEVEL`. Removed keys are part of the signature that a live model switch compares, so a switch to a model with no efforts would be refused with only a log line. Upstream's version also misses an effort that a model no longer lists. Source: approved plan.
- Decision: four view models subscribe to the store, without a queue hop, because the store already sends on the main actor. No subscriber changes a selection or saves a setting. Source: approved plan.
- Decision: the composer's props carry the selected model's efforts, in `AgentComposerUIModels.swift` and `AgentModeViewModel+ComposerUI.swift`, which the plan didn't name. The composer redraws only when its props change, so a list that changed only a model's efforts would have left the effort control out of date. Source: review finding.
- Decision: the effort control is hidden, not disabled, when a model has no efforts. A compatible backend that takes no model therefore loses its disabled control. Source: approved plan.
- Decision: the receipt time is taken when the initialize response is parsed, and the parser drops the list for compatible backends. Source: approved plan.
- Decision: the branch was rebased onto `d50b9c9ab` before this item, because #363 and item 3 both edit `AgentMCPSelectionResolver.swift`. Four suites passed on the result (46). Source: orchestrator judgment.
- Evidence: `ClaudeDiscoveredModelTests` (10) pass, and so do the three catalog tests from item 1. `make dev-format` left every file unchanged, and `make dev-lint` passes.
- Evidence: four deliberate breaks each made the matching test fail: no effort filter in Agent Mode, an Oracle list published only when its content changes, the list kept for compatible backends, and the coordinator ignoring the session's agent.
- Review: the agent's review found the effort control described above, a refresh that could still run after its window closed, and a test that wouldn't notice a dropped model. All three are fixed, and the last round had no findings.
- Not covered: no test checks that the effort control is hidden, because that is in the view.
- Deferred: the refactor review proposed one value for the reported list and its receipt time. They stay two fields of the initialize snapshot, as upstream has them.
