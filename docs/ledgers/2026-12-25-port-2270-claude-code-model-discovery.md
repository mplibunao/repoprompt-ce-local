# Run ledger: port of upstream PR 2270, Claude Code model discovery

Request: upstream PR 2270 (commit `2a3f7dd2d`) · Plan: a local deep plan, not committed

Make Claude Opus 5.6 and Claude Sonnet 5.6 selectable by name, with their effort levels, in Agent Mode and for the Oracle, and list newer Claude models once a native Claude Code session reports them.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Opus 5.6 and Sonnet 5.6 as named models | done | engineer · Orchestrate 1/4: Opus 5.6 and Sonnet 5.6 named models | `feat(models): add Claude Opus 5.6 and Sonnet 5.6 to the Claude Code catalogs` |
| 2. Parser and store for the reported model list, not yet fed | done | pair · Orchestrate 2/4: model list parser and store | `feat(models): parse and store the model list Claude Code reports` |
| 3. Agent Mode and Oracle catalogs, saved model IDs, and the strict MCP check | done | pair · Orchestrate 3/4: catalogs, saved IDs, strict MCP check | `feat(models): list the Claude models that Claude Code reports` |
| 4. Effort filters, refresh, and feeding the store | done | pair · Orchestrate 4/4: effort filters, refresh, feed the store | `feat(models): discover Claude models from Claude Code sessions` |
| 5. Review against upstream, live checks, and pull request | pending | Codex reviewer · Review: port 2270 against upstream | `fix(models): keep the effort label current and saved model IDs with a suffix`, `test(models): make the refresh test independent of stored effort preferences`, `docs(ledgers): record the upstream review of the Claude model discovery port`, `fix(mcp): refuse a Claude model ID with two efforts`, `fix(agent-mode): let a composer effort choice replace a saved suffix`, `fix(claude): send the effort the newest model list allows`, `docs(ledgers): record the second review of the Claude model discovery port`, `fix(agent-mode): save an effort choice that drops a saved suffix`, `fix(agent-mode): keep the model of an effort edit while Claude is disconnected`, `fix(claude): check the effort again when a list arrives before a message`, `docs(ledgers): record the recheck of the Claude model discovery port`, `fix(agent-mode): ignore an effort edit while a saved session loads`, `fix(claude): clear an effort that the model no longer lists`, `fix(claude): hold back a message whose effort is out of date`, `docs(ledgers): record the final recheck of the Claude model discovery port`, `revert(claude): go back to one settings check before a message`, `revert(agent-mode): stop saving an effort choice on a saved session`, `fix(claude): skip a live update that repeats a clear`, `docs(ledgers): record how the Claude model discovery port was narrowed`, `fix(claude): skip a repeated clear while a process starts`, `docs(ledgers): record the final reads of the Claude model discovery port` |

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
- Decision: an explicit MCP `model_id` must name a listed model, and if it includes an effort, a listed one. An ID without an effort works. Role labels and stored role pins skip that check. It is in the same commit as the relaxed check for unknown saved models, so no commit relaxed that check without it. An ID with two efforts still passed until `fix(mcp): refuse a Claude model ID with two efforts`. Source: approved plan.
- Evidence: `ClaudeDiscoveredModelTests` (7) pass, eight catalog suites pass together (67), and `ClaudeCompatibleRuntimeSupportTests` (5) pass. `make dev-lint` passes.
- Evidence: two deliberate breaks made the tests fail as intended. With the saved-ID check after the effort check, a saved `claude-opus-9-1:xhigh` became `opus`. With the store asked too late, the menu offered efforts the model doesn't list.
- Review: the agent's review led to two test fixes, one of which covers the Context Builder restore path. The reviewer withdrew a finding about two reads of the list in one menu build, because those reads and the update all run on the main actor.
- Deferred: `claudeMenu(for:agentKind:)` defaults `agentKind` to nil, and a caller that leaves it out would get efforts the model doesn't list. All three callers pass it. In `list_agents`, a discovered model with exactly one effort shows its name without the effort, while its `model_id` is right. No model reported so far has only one.
- Deferred: the refactor review proposed three cleanups, and none was made. An Oracle lookup that misses the built-in list converts every discovered model, which is one model today. One Agent Mode list build reads the store twice. The MCP resolver calls the Claude adapter directly, as upstream does.

## 4. Effort filters, refresh, and feeding the store

- Decision: Agent Mode, the headless Context Builder, and the Oracle each drop an effort that the reported list doesn't give a discovered model, only for native Claude Code. Built-in models keep the efforts the app ships. The model and the saved selection stay as they are, so an effort that returns to the list works again. Source: approved plan.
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

## 5. Review against upstream, live checks, and pull request

A Codex-backed session that didn't write the code compared the whole branch with upstream's commit and reviewed it for defects. It found no blocker.

Differences from upstream. The reviewer judged each one justified or harmless once the findings below were settled:

| Difference | Reason |
|------------|--------|
| Sonnet 5.6 is built in | Upstream leaves it to discovery, which hides it until the first session |
| No Model Router, Auto Effort, or routing profiles | This repository excludes them |
| The parser is in the provider package and keeps efforts as strings | The package owns the Claude protocol and can't import app types |
| The parser checks an alias's target before it removes `[1m]`, and rejects an ID that ends in a newline | Upstream accepts such an ID, which then changes when the list is saved and loaded |
| The store uses `@TaskLocal` and Combine, and compares the new list with the saved one | See item 2 |
| Four view models subscribe to the store | Upstream's Observation and event bus code doesn't exist here |
| The composer's props carry the model's efforts | See item 4 |
| The effort filter is in the session controller | See item 4 |
| `CLAUDE_CODE_EFFORT_LEVEL` from the user's shell isn't removed | See finding 2 |
| A dropped effort is cleared in a running process | Upstream never sends null, so the old effort can stay. See "Third round" |
| An effort choice on a saved, unchanged session isn't saved by itself | See "Accepted limitations" |
| The model and effort aren't compared again after the settings reply. The ownership and launch checks still run | See "Accepted limitations" |
| A saved ID is compared exactly with the built-in models | See finding 4 |
| Upstream's unrelated steering cleanup in the coordinator is left out | Discovery doesn't need it |

Findings, all rated should-fix:

1. The first request of a session uses the model list from before that session started. Withdrawn at first, because it seemed to affect one launch only. That was wrong: a running process doesn't notice a new list by itself, so the difference lasts until the user changes the model or effort, or the process ends. The second review raised it again, and it is fixed (see below).
2. A model without efforts can still inherit `CLAUDE_CODE_EFFORT_LEVEL` from the user's shell. Withdrawn. The approved plan keeps the user's own variable, and it does no harm: on Claude Code 2.1.358, `claude-haiku-4-5-20251001`, which supports no effort, answered the same with the variable set to `xhigh` and without it.
3. The composer's effort label could keep an effort that a new list had dropped. Fixed: the provider controls are rebuilt before the composer syncs.
4. A saved built-in model with `[1m]` or a date added, such as `claude-opus-5-6[1m]`, still became `opus`. Upstream does the same. Fixed: a selection is compared by its exact ID, and only the check for duplicate rows ignores the suffix.
5. An MCP `model_id` can name a discovered model without an effort, although `list_agents` shows only the IDs with one. Withdrawn. Built-in models accept such an ID too, and the effort then comes from the user's preference, limited to what the model lists.

The second look confirmed both fixes and added one nit: the refresh test relied on no effort preference being stored on the machine. Fixed: the test now starts from a list that offers only High.

- Evidence: on `05e275149`, rebased onto `8f23d4d00`, 43 app suites that cover the changed files pass (575 tests), and so does `ClaudeCompatibleRuntimeSupportTests` (5). `ClaudeDiscoveredModelTests` (10) passes again after the last test edit.
- Review: a second agent read the ledger, the change to `provider-plugins.md`, and the new code comments, and found nothing to change.
- Decision: the branch was then rebased onto the release candidate `aaca8cb70`, which holds #364. Both changes edit `observeRuntimeInit`. The function keeps #364's auto-compact window and return value, and passes the model list to the store first, above the check that returns early for other runtimes. Source: approved plan.
- Evidence: after that rebase, 11 suites that cover the coordinator and the catalogs pass (120 tests).
- Evidence: `pr-ready` passed on `09cf7c61a` for `origin/main..HEAD`, before the later rounds.
- Pending: `pr-ready` on the final branch, whose result goes in the pull request, the debug-app checks, and the pull request itself.

### Second review

Two more reviewers from other model families read the branch before the rebase onto the release candidate. One had no findings. The other found three should-fix defects. The first fixes solved each case as reported, and that reviewer's recheck then found three more cases next to them, listed under "Second round":

1. Agent Mode built its first request before Claude Code reported the new list, and a running process wasn't told when a later list changed the effort. A change the user made did reach it. The composer could show Low while the process ran with High. The controller now passes the reported list to the store first and builds the request from it. Before every message, including the first, it compares the current choice with its last request, whose reply may still be on the way, and sends the choice only when it differs. Upstream already applies the composer's choice before each turn, in code that this repository doesn't have.
2. After a handoff to a model ID with an effort, such as `claude-opus-9-1:high`, that effort won over one the user picked later in the composer. Picking an effort now drops the suffix from the tab's model ID. A new list alone never changes a saved ID, and a tab controlled through MCP keeps the ID it was given.
3. MCP accepted a model ID with two efforts, such as `claudeCode:claude-sonnet-5-6:high:low`, and the launch sent `claude-sonnet-5-6:high` as the model name. It is now refused.

- Decision: picking an effort drops the suffix instead of replacing it, because the composer's own model menu selects IDs without one. The stored preference then applies, and falls back to a listed effort when a later list drops it. Source: orchestrator judgment.
- Decision: the settings last sent are recorded before the reply arrives. If the request is refused or times out, that record is cleared, unless a newer request has replaced it. The failure is logged, the message is attempted once without an immediate retry, and the next check sends the settings again if they are still needed. Source: orchestrator judgment.
- Evidence: each fix has a test that fails without it. For the first, a scripted stand-in for `claude` records the requests and two user messages written to one process. It answers only control requests, so it shows the order and content of what the app sends, not two completed turns. A separate fake runtime shows that the coordinator runs the check before each message and still sends the message after a failure.
- Corrected later: a request that names only the model doesn't clear an effort the process already holds, so comparing requests alone wasn't enough. See "Third round".

### Second round

The reviewer that found the three defects checked the fixes, confirmed them, and found three more should-fix cases next to them:

1. Picking an effort on a saved handoff dropped the suffix only until the tab was reopened, because the session wasn't marked as changed and its save was skipped. Fixed by marking it, and removed again under "Narrowing".
2. Picking an effort while Claude Code was disconnected turned `claude-sonnet-5-6:high` into `opus`, because the model menu's check rejects every model of a disconnected provider. An edit that only drops the suffix now keeps its model.
3. A list that arrived while the check before a message waited for its reply left that message at the earlier effort. Fixed by repeating the check once, and removed again under "Narrowing".

- Decision: the effort menu stays enabled on an open tab while Claude Code is disconnected. The edit keeps the model, and sending stays unavailable. The model menu has no entries for a disconnected provider. Source: orchestrator judgment.
- Evidence: `testEffortChoiceKeepsTheModelWhileClaudeIsDisconnected` fails without the second fix.

### Third round

The same reviewer confirmed that the fixes solve their cases, and found one blocker and two should-fix defects:

1. Blocker: the mark from the second round could replace a session's file with an empty transcript when the user picked an effort while the session was loading. A test reproduced it. Fixed by ignoring the choice during a load, and removed together with the mark under "Narrowing".
2. When a discovered model stopped listing the effort that a process was running at, and the app had no listed effort to send instead, it sent only the model. The process then kept the old effort. The request now sets `effortLevel` to null. A model ID without an effort can also move to another listed effort, such as from High to Medium, and that needs no null.
3. A list that arrived during each of the two checks left the message at an effort the newest list doesn't have. Fixed by not sending the message, and removed under "Narrowing".

What Claude Code 2.1.358 does with the effort, measured with the real CLI and a local server that recorded its requests, without calling a model. Each row follows the one above in the same process, on Sonnet 5.6:

| Settings request | Effort in the next message |
|------------------|----------------------------|
| Model only, new process | medium, the default |
| Model and `low` | low |
| Model only | low |
| Model and `effortLevel: null` | medium |
| None | medium |

- Evidence: a new process given the null right away also used medium, so null and the model alone mean the same there. With `CLAUDE_CODE_EFFORT_LEVEL` set, the variable decided the effort in every case. The Agent SDK reference describes the same rules: settings requests merge, and null returns the session to the model's default.
- Decision: a request that drops an effort sends null only if the process was sent an effort before. A new process that has no effort to send gets the model alone, so the request doesn't override what the user configured for Claude Code. When the check before a message is refused and the process is still the chat's own, the message still goes out, and the next check sends the clear again. A refusal of the settings sent at start ends the start. Compatible backends' requests don't change. Source: review finding.
- Decision: this differs from upstream, whose `main` at `9e23fd6c7` checks whether the model supports an effort when it chooses one, but never sends null. The table is the reason. Source: review finding.
- Evidence: `testRunningProcessGivesUpAnEffortItsModelNoLongerLists` fails without the clear. It covers a refused clear, its retry, no repeat, and the effort's return on one scripted process.
- Not covered: how the real CLI treats the same settings sent again after a refusal. The test uses the scripted stand-in.

### Fourth round

The reviewer found two blockers and two should-fix defects in the third round's fixes:

1. Blocker: a session whose load failed also counts as loaded, so an effort choice could still save it over its file.
2. Blocker: refusing to send used the existing recovery for unsent messages. In a background tab, that recovery can replace newer typing with the old message.
3. The comparison after the second check could let a message through when a list changed and changed back, and could refuse one when two forms of a model ID meant the same model and effort.
4. A live update repeated a clear that had already succeeded.

### Narrowing

Three rounds of fixes had each led to a defect that `main` already has: a save doesn't check whether the session has loaded (#444, #456), and a model pick on a saved, unchanged session isn't saved (#453). The port now leaves those parts to these issues.

- Decision: an effort choice no longer marks a session for saving, and the guard for loading sessions is gone with it. The reviewer withdrew the second round's finding 1. The third round's finding 1 and the fourth round's finding 1 no longer apply, because an effort choice alone no longer gets a saved, unchanged session saved. Source: review ruling.
- Decision: one check before each message, without a repeat or a refusal to send. The reviewer withdrew the second round's finding 3. The third round's finding 3 and the fourth round's findings 2 and 3 no longer apply. Source: review ruling.
- Decision: a live update skips a clear that the process was already sent, unless it failed. This settles the fourth round's finding 4 for a process that has started. "Final reads" covers one that is still starting. Source: review finding.
- Evidence: the test of the clear now includes a live update after the clear succeeded, and fails without this change.
- Evidence: the port adds no mark for saving, no save call, and no refusal to send. An effort choice can reschedule a save, as on `main`. It drops the suffix in the open session, in memory. On its own it doesn't mark a clean session as changed, so the save skips it and the session's file keeps the suffix.
- Removed tests: `testEffortChoiceOnASavedHandoffSurvivesReopening`, `testEffortChoiceWhileASavedSessionLoadsKeepsItsTranscript`, `testListArrivingDuringTheStepReachesTheProcessBeforeTheMessage`, and `testMessageIsNotSentWhenTheSecondStepIsAlsoOutOfDate`. `testTurnOnARunningProcessSendsOnlyWhatANewerListChanges` lost its last check. That check showed that the controller used the effort it was given although a newer preference was stored, which was part of the repeated check.

### Final reads

Both reviewers read the narrowed branch. Gemini Neon recommended merging and had no findings. GPT-6.3 Astra recommended merging after one should-fix defect:

- A live update that arrives while a process is starting waits for the settings request in progress. If that request was a clear and the waiting choice resolved to the same clear, the start then sent it again. A refusal of the second one would have ended the start before the first message. Fixed: the start skips a repeated clear too, with the same comparison as a live update.
- Evidence: `testStartingProcessIsToldOnlyOnceToGiveUpAnEffort` fails without the fix. It holds the first two settings replies of the scripted stand-in until a live update arrives, and answers a third at once.
- Decision: #453 now also covers a picked Claude effort, which was a condition of the ruling that accepted the first limitation below.

### Accepted limitations

Both are intentional.

- This one concerns a loaded chat that a manual handoff left on a model ID with a suffix. An effort picked there holds for the open session. Reopening the session before another change saves it can restore the old effort, while the menu shows the new one. A choice made while a session is still loading can change the stored preference, and the load can then bring the old model ID back. `main` has this for every model pick, and #453 tracks it. Upstream marks the edit for saving, and its save first refuses a session whose load is pending, was interrupted, or failed. This repository's save has no such check, so the fix waits for the save refusals of #444 and #456.
- When a conflicting model list arrives while a settings reply is pending, one message can use the previous effort. This concerns discovered models only. A later check corrects it once the list is stable and the request succeeds, so repeated reports or refusals can keep the old effort for more than one message. The CLI may fall back to an effort the model supports, but that isn't guaranteed. Upstream checks the selection again after the reply and doesn't send the message if it changed. An unsent steering message is then combined with the newer draft, as long as the chat still has the same session. An ordinary message stays in the chat, and the composer doesn't get it back. Here, the same check would either skip that recovery or overwrite newer typing, so the port doesn't add it.

### Found outside the port, not fixed

- Some edits can save a session while it loads and empty its file (#456): attaching or removing an image or a tagged file, renaming the session, and switching auto-edit. None of them checks whether the session has loaded, and neither does the save. A check in `saveSession` would cover them all. Read from the code, not reproduced.
- With `CLAUDE_CODE_EFFORT_LEVEL` set in the user's shell, Claude Code 2.1.358 ignores the effort picked in the composer: a request for `low` still ran at the variable's `high`. Agent Mode passes the variable on. Measured with the CLI, not in the app.
- Sonnet Latest and Haiku Latest offer fewer efforts than the models they now point to. The Oracle lists Low to High for Sonnet Latest and none for Haiku Latest, and Agent Mode rejects `sonnet:xhigh`, while Claude Code reports all five for both. Upstream has the same gap.
- The catalog's 200K context window for `sonnet`, `opus`, and `haiku` is out of date.
- A refused live model switch is only logged, so a compatible backend may keep running the old model. Read from the code, not reproduced.
- A model picked in the composer's menu on a saved, unchanged session is lost when the session is reopened before anything else changes it, because the pick doesn't mark the session as changed (#453). Read from the code, not reproduced.
- `AgentModeViewModel` replaces a restored session's model with the default when its provider is unavailable at that moment. Read from the code, not reproduced.
- `make dev-test FILTER=…` passes the filter unquoted, so a filter with `|` or parentheses fails in the shell. `./conductor test --filter '…'` works.
