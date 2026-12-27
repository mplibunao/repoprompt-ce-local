# Keep a connection's worktree when another worktree loads

An MCP connection bound to a worktree lost its file tools as soon as another worktree loaded or unloaded in the same window (#595). Every later file or Oracle call was refused until I bound the connection again.

| Item | Outcome | Commit |
| --- | --- | --- |
| Count worktree loads per root, and check the session's current checkout | done | Keep a connection's worktree when another worktree loads |
| Take over the worktree a session moved to | done | Move a connection to its session's current worktree |
| Save a selection with the paths of the checkout it was made in | done | Save a selection with the paths of its own checkout |

## Cause

A bound connection stores a copy of its tab's file access, and each call checks that the copy is still valid. That check used one count of worktree loads and unloads for the whole window. Any other worktree moved it.

## What changed

The store now counts loads and unloads per worktree root. A stored copy depends only on the roots it uses. Losing one of them ends the copy for good, even when the same path loads again: a root's count only goes up and is never removed.

Oracle calls and selections also check that the session still uses the checkout the connection was bound to. The file tools use the same check after their own stricter one.

- The check compares the worktree roots, not the session. A new session that reads the same files keeps the connection working.
- The check runs after the last wait, before a stored copy is used or installed. A tab that is gone or has unclear bindings doesn't match.
- When the session has moved, the call is refused once and the connection takes over the session's current worktree. The next call works there. The file tools already did this, so I moved their code into a helper that all of them call.
- If the session's worktrees aren't known yet, they are loaded first.
- `manage_selection` reports "The bound worktree scope is unavailable" when it has no usable checkout, as the edit tools do. Before, it could answer with an empty selection. Clearing the whole selection needs no checkout and still works.
- A selection is saved with the workspace's own paths, even when the session moves while `manage_selection` or a file creation is running. Both pass on the checkout they worked with, and the paths are converted with that one, once.
- When a connection is bound again while an old copy is still being checked, the copy of the new bind stays.
- A bind never stores a copy for a run, so a run keeps the file access it started with.

I looked at every other user of the store's count. The lookup resolver, the per-connection cache, and automatic selection each compare the session, its worktrees, and the workspace roots themselves. Context Builder's review target has its own authorization and never used the count.

## Tests

Each test failed when I broke what it protects:

- `testScopeSnapshotFollowsOnlyItsOwnRoots` in `WorkspaceRootBindingProjectionTests` failed before the change with "another owner's worktree must not end this scope when it loads". It also failed when any unload moved every root's count, and when an unload removed a root's count.
- `testStoredCheckoutFollowsItsSessionToAnotherWorktree` in `BindContextFileAuthorityTests` moves a session twice. Each reader refuses the old checkout once and then reads the current worktree.
- `testStoredCheckoutFollowsItsSessionBackAfterAnotherBind` binds again after a move and then moves the session back. One call is refused and the next one works.
- `testStoredCheckoutServesANewSessionThatReadsTheSameFiles` keeps the connection working when a new session reads the same files, and refuses unknown worktrees or a root that is listed twice.
- `testTabChangeDuringValidationIsNoticed` changes the tab during the last wait of a bind, a new lookup, and a stored copy, and binds the connection again during that wait.
- `testSelectionChangeWhileTheSessionMoves` moves the session before or during `manage_selection`, and during `file_actions`, and checks that the saved selection has the workspace's path.
- `testSelectionInAFolderInsideItsWorktreeKeepsItsPaths` selects lines of a file when the workspace folder lies inside its own worktree.
- `testMissingWorktreeStillAllowsClearingTheSelection` deletes the worktree folder.

## Not covered

A connection whose own worktree unloads and loads again, for example after I switch the workspace away and back, still needs a new bind.

A file search that is running when its session moves finishes on the checkout it started on. The next call checks again.
