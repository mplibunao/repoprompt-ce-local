# The app matches tool operations regardless of case

This was a direct request. It had no issue and didn't need a separate plan.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. One way to read an operation | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(mcp): match tool operations regardless of case` |
| 2. Wrapped `apply_edits` arguments in headless mode | done | none, written by the orchestrator | `fix(mcp): read wrapped apply_edits arguments once in headless mode` |
| 3. Selection updates before exports and Git diffs | done | builder | `fix(mcp): wait for selection updates before workspace exports` |

## 1. One way to read an operation

- Decision: `MCPDomainProtectedMutationToolProvider.operation` reads the operation of `manage_selection`, `bind_context`, `manage_workspaces`, `manage_worktree` and `file_actions` in lower case and without the spaces around it, like that of `prompt` and `workspace_context`. Source: request, and orchestrator judgment for `file_actions`.
- Decision: it ignores the spaces for all these tools, although `manage_selection`, `manage_workspaces` and `file_actions` refuse an operation with spaces around it. One rule is simpler, and those tools still refuse such a call. Source: orchestrator judgment.
- Decision: `MCPDomainReadToolProvider` also ignores case and surrounding spaces when deciding whether a `prompt`, `workspace_context` or `git` call waits for selection updates. The `prompt` entry in `MCPDomainToolCatalog` follows this rule too. Source: review findings.
- Decision: `MCPDomainProtectedMutationToolProvider` doesn't use the operation names in `MCPDomainToolCatalog`. They label calls in the diagnostics, where `rename` becomes `move` and an operation that isn't listed becomes `unknown`. Source: orchestrator judgment.
- Evidence at `7ee90759c`: 95 tests in `RepoPromptDomainRuntimeTests` and 247 app tests passed. The product built. Removing the changes broke the tests for operation matching and selection waits.
- Not checked yet: the debug app.

## 2. Wrapped `apply_edits` arguments in headless mode

- Decision: headless mode unwraps the arguments of an `apply_edits` call once, where the call comes in. The permission check and the tool read the result. The app already works this way. Source: request.
- Decision: the permission check takes the kind of an `apply_edits` request from `ApplyEditsRequestBuilder.mode(of:)`, which the tool uses as well. It ignores `null` in `rewrite` or `edits`. If the edit mode can't be parsed, check replace. Source: review finding, and orchestrator judgment for the last part.
- Decision: the other tools in headless mode keep their arguments as they come. The step also takes out routing fields, and `bind_context` needs its `context_id`. Source: orchestrator judgment.
- Decision: `ApplyEditsRequestBuilder.build(from:)` is gone, because nothing but a test used it any more. Source: orchestrator judgment.
- Evidence: `testHeadlessChecksThePermissionForTheEditThatTheToolMakes` and `testHeadlessRefusesAWrappedRewriteWithoutItsPermission` failed without `7ee90759c` and passed with it.
- Not checked yet: headless mode with a real client.

## 3. Selection updates before exports and Git diffs

The review found that only `prompt` waited for the selection before the export function it shares with `workspace_context`. Both now wait for selection updates that the domain runtime has already accepted for that context.

The wait for a Git diff and the tab lookup accepted `" Selected "`, but publication rejected it. The read provider now trims the scope and converts it to lowercase once, before any of the three steps.

`testExportsAndSelectedDiffsWaitForPendingSelection` checks that a pending update finishes before either export or a diff of selected files reads the selection. `testGitPublishesTheSelectedFileWithSpacesAroundTheScope` checks the scope and files in the saved snapshot.

## Limits

In the app, tool operations are matched regardless of case. The headless server still needs the exact lowercase spelling (#730).

`history` matches its operation exactly.

An `apply_edits` call whose new text is a JSON object or array can be refused, depending on how the arguments are wrapped (#729). This change doesn't touch that.
