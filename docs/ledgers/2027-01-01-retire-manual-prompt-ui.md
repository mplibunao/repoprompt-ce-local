# Run ledger: Retire unused code and the interface for hand-written prompts

Request: none · Plan: `retire-manual-prompt-ui-2027-01-01.md`

Remove code that nothing calls, and the parts of the app that only served a person who writes prompts by hand. Everything that agents use through the MCP tools stays. The plan has four parts, each with its own pull request. This ledger starts with the first part, the unused code. The other parts wait for a decision about what may leave the app.

Base: `main` at `0f6b8bde3`, build 93. The plan was written on build 92 (`bac1fc876`). Build 93 didn't change a file that the plan's first part names, and it doesn't use any of the removed names. The plan's line numbers for that part still hold.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Remove the code that nothing calls | done | engineer · Orchestrate 1/1: retire unused code; engineer · Refactor: retire unused code | `chore: remove code that nothing calls` |

## 1. Remove the code that nothing calls

- Decision: these parts go, because nothing in the app calls them. Source: approved plan.
  - In `Sources/RepoPrompt/Infrastructure/Diffing/`: `DiffParser.swift`, `ChangeManager.swift`, `ChangeApplier.swift`, `OptimalLineFinderUtility.swift` and `DiffChunk.swift`. They parsed `<file>` blocks from a model's answer and applied the edits in them. `apply_edits` uses the engine in `Sources/RepoPromptDomainRuntime/`, which stays.
  - `OverallSummary`, `AIResponse` and `FileChange` in `AIMessage.swift`.
  - `ContextBuilderView.swift`. The Context Builder tab beside a chat shows `ContextBuilderAgentView` directly.
  - In `SystemPromptService.swift`: `mcpAgentPrompt`, `mcpPairProgramPrompt`, `mcpBuilderPrompt`, `getFileRecommendationPrompt`, `refinementPrompt` and `formatTimeout`.
- Decision: code whose last caller went with these parts goes too, even if a test still used it. That covers `DiffApplicator.revert`, two error cases in the same file, two stage names and three fields in `EditFlowPerf.swift`, and `OracleViewModel.selectSession(byShortID:)` with its counter. Source: the plan's rule that nothing stays in the app only for a test.
- Decision: `RepoPromptWorkflowPrompts.rpBuildCore` stays although nothing uses it now, because texts in the workflow folder change only with approval. Source: approved plan.
- Left in place: code that had no caller before this change either and that the plan doesn't name. That is `escapeString` in `PromptPackagingService.swift`, `scoreMatch` in the runtime's `DiffChunk.swift`, `myersDiff`, `ratio` and `applyEditOperations` in `DiffApplicator.swift`, and the stage name `chatContentParse` in `EditFlowPerf.swift`.
- Left in place: `WindowKind.contextBuilder`. Only the removed `ContextBuilderView` set it, and the app never showed that view. The app writes each window's kind into the saved window session, and older builds read it there. Removing the value needs a look at that format first.
- Declined from the refactor review: moving `RepoPromptDomainRuntimeExport.swift`, the last file in `Infrastructure/Diffing/`. The move doesn't change behavior, and it makes later ports from upstream harder. Source: orchestrator judgment.
- Tests, old name to new or removed:

  | Test | Now | Contract |
  | --- | --- | --- |
  | `DiffParserRecoveryTests/testExtractFileEntriesPreservesQuotedSpacePathsSelfClosingDeletesAndTruncatedBodies` | its second half is `GitDiffPatchParsingTests/testExtractChangedLinesReadsSpacedPathsNoNewlineMarkersAndNewFiles`, with the same assertions; its first half is removed | The second half protects the changed-lines file of published Git diffs. The first half protected reading `<file>` blocks |
  | `DiffApplicatorTests/testRevertRestoresRemovalOrder`, `testRevertPreservesMixedOperationAndBoundarySemantics`, `testRevertReturnsEmptyBeforeValidatingStartLine` | removed | Undoing a diff chunk, which nothing in the app does |
  | `MCPOracleCompletionPolicyTests/testGeneratedAnswerKeepsTheLatestSelection` | removed | Opening a Context Builder answer from the removed view. The chat's Oracle popover finds its chat another way, which `AgentOraclePillRoutingTests` covers |
- Evidence: the final code builds both products, `RepoPrompt` and `repoprompt-mcp`, and passes format, lint and the guardrails. The full root suite passes with 3,260 tests and the provider packages with 17. Build 93 has 3,264 root tests. The difference is the five tests removed above and the one added.
- Evidence: every name in the deleted lines was counted again over the app, the packages and the tests. Apart from the code left in place above, no declaration is without a use.
- Evidence: the moved test failed when the line number of a removed line was off by one, and passed again without that edit.
- Reviews: two reviewers found no live code cut by mistake. The refactor review ended without an open finding.
- Not checked in this run: the change in the debug app.
