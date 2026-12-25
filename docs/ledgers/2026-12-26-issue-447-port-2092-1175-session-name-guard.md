# Run ledger: port upstream PRs 2092 and 1175, automatic names stop replacing chosen names

Request: issue #447 · Plan: `port-2092-1175-session-name-guard-2026-12-26.md`

Three things name a tab on their own: an agent's `set_status` call, a Context Builder run's task name, and an Oracle chat title. They could replace a name that I chose or that a calling agent passed as `session_name`. The run ports upstream PR 1175 and the default-name guard from upstream PR 2092, so an automatic name applies only while the tab still has a default name such as `T2`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Guard the rename, and use it for Context Builder task names and Oracle titles | done | engineer (Claude Sonnet 5.5) | `fix(tabs): keep a chosen tab name when a task name or chat title arrives` |
| 2. Guard `set_status`, and report whether the name applied | pending | | |

## Scope and differences from upstream

- Decision: port only the guard from upstream PR 2092. Its changes for sessions that run without a window have no counterpart here. Its handling of a `session_name` on a reused empty tab can't be reached here, because every `agent_run` start makes a new tab. Source: approved plan.
- Decision: the check is inside `PromptViewModel.renameComposeTab`, behind `onlyIfDefaultName`. Upstream checks in each caller. Reason: the function reads and writes the same tab record, so the check can't look at one tab and the write change another. Source: approved plan.
- Decision: an automatic name that is itself a default name, such as `New Chat` or `T5`, is refused from every source. Upstream refuses only a placeholder chat title. Reason: one condition covers all three sources, and an Oracle reply without a title no longer turns `T2` into `New Chat`. Source: approved plan.
- Decision: the default names are empty, `T<number>`, `New Chat`, `Untitled Chat`, `Untitled`, `Agent Session`, and `New Session`, ignoring case and repeated whitespace. A tab stores a name and not who chose it, so a tab that I name `T5` myself can still be renamed automatically, as in upstream. Source: approved plan.

## 1. Guard the rename, and use it for Context Builder task names and Oracle titles

- Evidence: `AutomaticTabNamingTests` (2 tests), `MCPOracleCompletionPolicyTests` (7), `ContextBuilderSelectionTransactionTests` (6), and `AgentChatTitlebarSafetyTests` (14) pass. With the guard off at the three call sites, `testTaskNameKeepsANameChosenAfterTheRunStarted` reads `Generated` instead of `Chosen`, and `testOracleReplyNamesOnlyADefaultTab` reads `New Chat` instead of `T2` and `Useful title` instead of `Chosen`. The correctness review found no defects.
- Decision: keep the two branches of `OracleViewModel.processAIResponse`, one for a reply with a title and one without. A refactor review suggested merging them. They had this shape before the port, and merging them doesn't change what the port does. Source: orchestrator judgment.
- Decision: keep the table of default names as a test of the rename, not of the name check alone. The refactor review suggested splitting it to avoid creating a tab for each row. The whole table runs in about 0.07 seconds. Source: orchestrator judgment.
