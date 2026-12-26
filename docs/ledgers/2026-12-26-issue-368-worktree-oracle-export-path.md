# Oracle exports from a worktree

Distribution issue #368

I want to open an exported answer at the path in the reply, both from the scoped tab and from a shell.

| Item | Outcome | Commit |
| --- | --- | --- |
| Return the path the writer verified | done | `fix(oracle): return the worktree path of generated exports` |

## Return the path the writer verified

I changed the path in the reply because the writer already wrote the file to the right checkout and read it back. Both `oracle_export_path` and the `read_file` instruction now use that verified path. Errors after translation name the attempted destination.

Upstream PR 2278 changes which checkout gets a delegated review and still returns the logical path. I left its routing changes out. For caller-supplied destinations, `prompt` and `workspace_context` keep the logical paths from distribution PR #168.

On build 78 I could open the export from the scoped tab but my shell couldn't find it. `testGeneratedExportWriterReturnsActualBoundWorktreePath` reproduced the mismatch before the fix. It now opens the returned path on disk and through the bound lookup.

In `MCPExportWatchdogIntegrationTests`, I checked the path and instruction for a question and its continuation, plus the main-checkout path when only a secondary root has a binding. I ran 112 tests across the affected suites with no failures.

Part of #368 remains open. A child without a binding still can't read a checkout outside the visible roots. It needs to inherit or select the same worktree.
