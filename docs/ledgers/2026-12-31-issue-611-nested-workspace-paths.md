# Run ledger: absolute paths when the workspace folder lies inside its own worktree

Request: #611 · Plan: `issue-611-nested-workspace-paths-2026-12-31.md`

A tab or an agent session can be bound to a worktree, and the workspace folder can lie inside that worktree. This run makes the workspace path, the relative path and the worktree path of one file reach the same file, for reads, edits and selections.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Resolve nested workspace addresses in both lookups | done | pair · Orchestrate 1/1: #611 nested workspace paths; engineer · Refactor: #611 nested workspace paths | `fix(mcp): open a file by its workspace path inside its own worktree` |

## 1. Resolve nested workspace addresses in both lookups

The examples use the workspace folder `/repo/w` in the worktree `/repo`. The app saves the file `/repo/File.swift` as `/repo/w/File.swift`.

- Decision: an absolute path in the workspace folder is a workspace path, even if a file exists at that literal path. The file in the folder, `/repo/w/File.swift` on disk, has the workspace path `/repo/w/w/File.swift`. Choosing by what exists would let a new file change the target of an edit. Source: approved plan.
- Decision: the deepest worktree that contains the path counts first, and only folders bound to that worktree can change the path. If several of them contain it, the first in lexical order counts, because paths are saved that way. Source: approved plan.
- Decision: one helper, `projectedInputPrefix`, decides this for `translateInputPath` and for the store's exact lookup. Source: approved plan.
- Decision: each path is converted once. Converting a worktree path a second time used to do nothing and now leads to another file. The preview of `manage_selection` and the row actions in the context drawer therefore pass worktree paths on without converting them again, and the drawer looks up the lines of a row by its worktree path. A row whose lines were saved under both paths of its file now shows all of them, also with a worktree beside the workspace. Build 90 showed only those of one path. Source: review and a separate check of every caller.
- Decision: creating a file, tagging a file in Agent Mode and selecting a Git artifact belong to this item. Before this run they already added a second `w/` to every saved path, and the file was then missing. With only the path fix they would have shown the other file with the same name. They now use `logicalizeSavedSelection`. Source: orchestrator judgment.
- Decision: a read adds its file to a form of the saved selection in which only paths that lie in a worktree are converted. Converting the whole selection, as the plan said, changed reads with a worktree beside the workspace. Source: review.
- Decision: if a read's file is already selected, the selection is saved again only if every entry still leads to the same file. Source: review.
- Evidence: on build 91, 125 tests in the four suites of the plan and 302 in 24 more passed, and so did format, lint and the app build. Before the refactoring, ten focused tests had 18 failures with the behavior of build 90 and none with the change. Each part of the change, switched off alone, failed at least one of them.
- Evidence: with a saved file `A.swift` and a selected line, I created a file, tagged a file and selected a Git artifact. Build 90 lost the entry each time. The path fix alone showed the other `A.swift`. With the full change, the entry and its line stayed. The window didn't show the tab in these runs, and the last limit below covers a tab that it shows. With a worktree beside the workspace, the results are the same as on build 90. These runs aren't committed as tests.
- Evidence: the plan expected its test of a repeated read to pass on build 90. Its own case, reading a selected file again, does. The test also reads a new file, which build 90 never adds to the selection in this layout.
- Review: six rounds, until only nits and the first two limits below were left.
- Refactor: the three row actions of `WorkspaceSelectionCoordinator` name their argument `checkoutPaths:`, and four functions there without a caller are gone, because they passed workspace paths on to them. The code behind a selection reply takes only a converted selection. The conversions say which form they expect. Source: refactor review.
- Not refactored: the drawer resolver's two row loops stay separate, because merging them would change behavior with a worktree beside the workspace. `applySelectionSlices` in `MCPServerViewModel.swift` has no caller, but another branch edits that file. The three row actions could require the lookup context that every caller already passes. Source: orchestrator judgment.
- Limit: with several workspace folders and overlapping worktrees, tagging a file can move a saved entry to the path of another file. Build 90 showed the wrong file there before and after the tag.
- Limit: if a file's lines were saved under two paths and neither path is in the list of files, its drawer row shows only one of the two ranges. Build 90 does the same.
- Not covered by a test: tagging a file and selecting a Git artifact in this layout, and the check in the drawer that a row has a worktree path.
- Limit: if a tab disappears while a preview of its selection runs, the token counts of that preview can be wrong.
- Limit, found in the debug app on January 1, 2027: tagging a file in the tab that the window shows can empty the tab's selection. A tag also updates the window's file view. The file view can't show a file if the workspace folder lies inside its worktree, or if the file exists only in the worktree. If the file view still showed other files, the app then saves the emptied view as the selection, within two seconds. The user has to select the files again. Build 91 has the same fault. In the nested layout it loses the files even if the file view showed the same ones, and this change keeps them then. A test that tags a file in both layouts failed with build 91 and with this change. It isn't committed, because it needs a fix.
- Evidence: the other nine live checks passed in a debug build of build 91 with this change and nine others. They cover the three paths of a file, selected lines, reads, the preview, an edit, a new file, an ordinary tab, a worktree beside the workspace, a switch between workspaces and the context drawer.
- Deferred: the fault with the tag, for its own issue.
- Deferred: three faults that build 90 has too, each for its own issue. With code maps off, the drawer can't clear a file's lines in a tab with a worktree. One old worktree path in a saved selection stops later reads from adding files. Reading a whole file keeps its old line ranges.
