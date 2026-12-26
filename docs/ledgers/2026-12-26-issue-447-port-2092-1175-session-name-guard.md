# Run ledger: port upstream PRs 2092 and 1175, automatic names stop replacing chosen names

Request: issue #447 · Plan: `port-2092-1175-session-name-guard-2026-12-26.md`

Three things name a tab on their own: an agent's `set_status` call, a Context Builder run's task name, and an Oracle chat title. They could replace a name that I chose or that a calling agent passed as `session_name`. The run ports upstream PR 1175 and the default-name guard from upstream PR 2092, so an automatic name applies only while the tab still has a default name such as `T2`.

The defect was visible in build 76 on December 26, 2026. Seven of eight sessions that I started with a `session_name` had another name within minutes, and a Context Builder run renamed a tab that I had named.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Guard the rename, and use it for Context Builder task names and Oracle titles | done | engineer (Claude Sonnet 5.5) | `fix(tabs): keep a chosen tab name when a task name or chat title arrives`, `test(oracle): fail the tab name test when its send ends early` |
| 2. Guard `set_status`, and report whether the name applied | done | pair (Claude Opus 5.5) | `fix(agent-mode): keep a chosen session name when an agent calls set_status` |

## Scope and differences from upstream

- Decision: port only the guard from upstream PR 2092. Its changes for sessions that run without a window have no counterpart here. Its handling of a `session_name` on a reused empty tab can't be reached here, because every `agent_run` start makes a new tab. Source: approved plan.
- Decision: the check is inside `PromptViewModel.renameComposeTab`, behind `onlyIfDefaultName`. Upstream checks in each caller. Reason: the function reads and writes the same tab record, so the check can't look at one tab and the write change another. Source: approved plan.
- Decision: an automatic name that is itself a default name, such as `New Chat` or `T5`, is refused from every source. Upstream refuses only a placeholder chat title. Reason: one condition covers all three sources, and an Oracle reply without a title no longer turns `T2` into `New Chat`. Source: approved plan.
- Decision: the default names are empty, `T<number>`, `New Chat`, `Untitled Chat`, `Untitled`, `Agent Session`, and `New Session`, ignoring case and repeated whitespace. A tab stores a name and not who chose it, so a tab that I name `T5` myself can still be renamed automatically, as in upstream. Source: approved plan.
- Decision: a rename by hand is protected once I submit it. If an automatic name arrives while I'm still typing in the title bar's dialog, the dialog drops my text, as in build 76 and upstream. Source: design review finding.
- Decision: the first useful automatic name wins, whichever source it comes from. An agent can't replace its own earlier title, and it can't rename its chat when I ask it to in a message. This matches upstream. Source: approved plan.

## 1. Guard the rename, and use it for Context Builder task names and Oracle titles

- Evidence: `AutomaticTabNamingTests` (2 tests), `MCPOracleCompletionPolicyTests` (7), `ContextBuilderSelectionTransactionTests` (6), and `AgentChatTitlebarSafetyTests` (14) pass. With the guard off at the three call sites, `testTaskNameKeepsANameChosenAfterTheRunStarted` reads `Generated` instead of `Chosen`, and `testOracleReplyNamesOnlyADefaultTab` reads `New Chat` instead of `T2` and `Useful title` instead of `Chosen`. The correctness review found no defects.
- Decision: `testOracleReplyNamesOnlyADefaultTab` waits until the reply's stream opens or the send ends, whichever comes first. Before, a send that failed before it opened the stream left the test waiting forever. Source: review finding.
- Evidence: with an unknown chat ID, the test now fails with the send's own error, and its suite ends in 6 seconds.
- Decision: keep the two branches of `OracleViewModel.processAIResponse`, one for a reply with a title and one without. A refactor review suggested merging them. They had this shape before the port, and merging them doesn't change what the port does. Source: orchestrator judgment.
- Decision: keep the table of default names as a test of the rename, not of the name check alone. The refactor review suggested splitting it to avoid creating a tab for each row. The whole table runs in about 0.07 seconds. Source: orchestrator judgment.

## 2. Guard `set_status`, and report whether the name applied

- Decision: `renameSession(target:to:)` renames the tab first and returns the name it applied. When the tab keeps its name, nothing else changes: the session index, the saved chat, the observers, and the Codex thread name follow only a rename that applied. Before the port they changed first. The tool then answers `session_name_applied: false` without a `session_name`. Source: approved plan.
- Decision: match upstream's session-ID check before a rename, where the tool finds its target and again just before the write. A tab without a session can still be named. Upstream's other checks there stay out. They compare the workspace ID, require exactly one tab with the ID, and refuse while the workspace is closing, was merged into another, or lost tabs when it was read. Source: design review finding.
- Decision: change the tool's description, which said "Rename the current agent session/tab". It now says that the name applies only while the tab has a default name. The `set_status` entry grows from 384 to 492 characters, all of it in the description (103 to 211). The input schema stays at 143. Source: approved plan, because `docs/architecture/mcp-tool-descriptions.md` requires it.
- Evidence: `AutomaticTabNamingTests` (4 tests), `MCPOracleCompletionPolicyTests` (7), `ContextBuilderSelectionTransactionTests` (6), `AgentChatTitlebarSafetyTests` (14), `MCPDomainStandaloneCompositionTests` (2), and the canonical definition snapshot test pass. The snapshot changes one line, the `set_status` description.
- Evidence: each fix was removed in turn. Without the default-name guard, `testSetStatusNamesADefaultSessionOnceAndARefusalChangesNothing` fails on the first call, on a placeholder title, and on the second title. Without either session-ID check, `testSetStatusMatchesTheSessionIDCheckBeforeARename` fails, at a different assertion for each.
- Evidence: one review covered correctness and refactoring. It found no defect in the app's code and nothing to refactor. It found that the new test replaced the session in a way the app rejects. The test now gives the live session another ID.

## Found outside the port

- Deferred: `resume_session`, or `steer` for a saved session that no tab holds, opens it in a tab named `T<number>`, and the next save writes that over the chat's name.
- Deferred: the standalone headless backend still replaces a name on every `set_status` call, and clears it when `session_name` is missing. Its own default names, `Prompt <number>`, aren't in the list above.
- Deferred: the read-file selection fallback in `MCPServerViewModel+TabContext.swift` copies a whole tab and can store the copy after a rename, which undoes the rename. Read in the code, not reproduced.
- Deferred: a second window can keep showing a tab's old name after another window renamed it.
- Deferred: a late Oracle reply can still name a tab that has a default name, even when the tab has moved on to other work.
- Deferred: upstream PR 2265, merged on December 25, 2026, stops asking an agent to name a session that already has a name. It's a candidate for a later port.
