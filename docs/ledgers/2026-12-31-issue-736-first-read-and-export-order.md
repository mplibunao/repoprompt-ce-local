# Run ledger: first reads in inactive tabs and selection updates in exports

Request: #736, #738 · Plan: `first-read-and-export-order-2026-12-31.md`

After an MCP client selects a tab in the background, its first read can be refused, because the read's own load of the tab's Agent session counts as a change of the binding. A `prompt` or `workspace_context` export, which writes the tab's prompt and selected files to a file, can also miss a file: a read that started before the export can add it to the tab's selection too late. Each problem is one item on its own branch, stacked in this order.

An Agent session is the saved Agent Mode conversation of a tab, with the Git worktrees it works in. A connection's binding is its stored copy of the tab it is bound to. Each binding has a generation, a number that changes when the connection is bound again, even to the same tab, or when the binding's worktrees change. A call compares it to tell whether its own copy is out of date.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Let the first read use the session it loads (#736) | done | pair · Orchestrate 1/2: first read uses the session it loads; engineer · Refactor: first read uses the session it loads | `fix(mcp): let the first read use the session it loads` |
| 2. Say which reads an export waits for, and test it (#738) | pending | | |

## 1. Let the first read use the session it loads (#736)

`manage_workspaces` `select_tab` binds a tab without loading its saved Agent session. The first read loads the session's worktrees, which starts a new generation of the stored binding. The read kept the old one and was refused as superseded.

- Decision: the read stores the loaded worktrees itself, before it waits for the window's folders, and takes the generation that this step starts. It never takes a generation that it only finds later, because that would accept a rebind by another call. Source: approved plan.
- Decision: this holds only for a stored binding without a run, when its Agent session goes from not loaded to loaded. A run is one execution of an agent, and the connection that serves it is bound to that run. A general early update could replace the binding of a run, or one whose worktree is missing. Source: approved plan.
- Decision: selecting a tab still doesn't load its session. File access means the checked record of the folders that the file tools may use (`FrozenFileToolAuthority`), and a binding can store one. Loading the session there would change when a selection fails, and wouldn't help other callers that bind without stored file access. Source: approved plan.
- Decision: `requiredFileToolAuthorityAndRoute` returns the file access together with the route it is valid for: the tab, window, workspace, run and generation. Only the path for a window without a routing coordinator (`domainRoutingCoordinator`) needs the route, for its last comparison. The check for an outdated binding from #741 is in the same function, so both ways to read run it once. Source: approved plan, and orchestrator judgment for #741, which landed during the run.
- Decision: a lookup whose worktrees equal the stored ones leaves the stored binding alone. Otherwise each lookup would compute two fingerprints of all worktrees. Source: refactor review.
- Rejected: leaving out the check of the loaded worktrees right before they are stored. The review found that it can't fail there. The approved plan asks for it, and it costs one lookup in the first read of a tab. Source: refactor review.
- Known limit: if two first reads of the same tab overlap, only the one that stores the loaded worktrees goes on. The other can be refused, and the client can retry it. Source: approved plan.
- Known limit: a read that is cancelled or times out while it waits for the window's folders leaves the loaded worktrees in the binding. They are valid, and the next read uses them. Source: approved plan.
- Known limit: reading the code shows two other first reads that can still be refused because they update the binding themselves. One belongs to a run whose worktrees aren't loaded yet. The other is in a tab without stored file access whose loaded session has moved to another worktree since the tab was bound. Both were so before.
- Known and left: `hydrateFileToolLookupSnapshotIfNeeded` compares the generation twice. That is older code. Source: refactor review.
- Evidence: on the sources without the change, `testFirstReadAfterSelectingAnInactiveAgentTabSucceeds` fails with `workspace_authority_superseded`, and `testFallbackReadUsesTheBindingHydratedByThatRead` fails as superseded. The first one uses the calls of a real client: `select_tab` without focus, then one `read_file`. With the change both pass, and the read returns the file of the tab's worktree.
- Evidence: `testBoundRouteReplacedDuringHydrationIsSuperseded` and `testBoundRouteReplacedDuringRootCatalogWaitIsSuperseded` now also bind the same tab again during the read. The read is still refused, and the newer binding stays.
- Evidence: `testAnOutdatedBindingAsksForANewBind` from #741 allowed the first read one retry. It passes without a retry now.
- Evidence: all 134 tests in `BindContextFileAuthorityTests`, `MCPExportWatchdogIntegrationTests` and `ToolOutputFormatterWorktreeTests` pass, and the app builds. Six parts were switched off one at a time, and at least one of the five tests above failed for each: storing the worktrees early, taking the new generation, keeping a newer prompt in the stored binding, the comparisons of generations in `fileToolLookupRouteMatches` and `fileToolLookupSnapshotIsCurrent`, the last comparison in the path without a routing coordinator, and the check for an outdated binding.
- Not covered by a test: the two tests of a first read use a stand-in for loading the session. Restoring a saved session from disk has to be checked in the debug app.
