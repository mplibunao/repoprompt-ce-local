# Run ledger: tool operations are matched regardless of case

Request: made directly, without an issue · Plan: none, one small change

Tool operations are matched regardless of case.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. One way to read an operation | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(mcp): match tool operations regardless of case` |

## 1. One way to read an operation

- Decision: `MCPDomainProtectedMutationToolProvider.operation` reads the operation of `manage_selection`, `bind_context`, `manage_workspaces`, `manage_worktree` and `file_actions` in lower case and without the spaces around it, like that of `prompt` and `workspace_context`. Source: request, and orchestrator judgment for `file_actions`.
- Decision: it ignores the spaces for all of them, although `manage_selection`, `manage_workspaces` and `file_actions` refuse an operation with spaces around it. One rule is simpler, and those tools still refuse such a call. Source: orchestrator judgment.
- Decision: the same holds where `MCPDomainReadToolProvider` decides whether a `prompt`, `workspace_context` or `git` call waits for selection updates, and for the `prompt` entry in `MCPDomainToolCatalog`. Source: review findings.
- Decision: `MCPDomainProtectedMutationToolProvider` doesn't use the operation names in `MCPDomainToolCatalog`. They label calls in the diagnostics, where `rename` becomes `move` and an operation that isn't listed becomes `unknown`. Source: orchestrator judgment.
- Evidence: the 95 tests of `RepoPromptDomainRuntimeTests` and 247 app tests in the suites that call these tools pass, and the product builds. The three new or extended tests, one for four tools, one for the others and one for the wait, fail without the code that they cover.
- Not checked yet: the debug app.
