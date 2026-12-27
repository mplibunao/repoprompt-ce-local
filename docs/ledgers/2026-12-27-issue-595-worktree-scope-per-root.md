# Keep a connection's worktree when another worktree loads

An MCP connection bound to a worktree lost its file tools as soon as another worktree loaded or unloaded in the same window (#595). Every later file or Oracle call was refused until I bound the connection again.

| Item | Outcome | Commit |
| --- | --- | --- |
| Count worktree loads per root, and check the session's current checkout | done | Keep a connection's worktree when another worktree loads |

## Cause

A bound connection stores a copy of its tab's file access, and each call checks that the copy is still valid. That check used one count of worktree loads and unloads for the whole window. Any other worktree moved it.

## What changed

The store now counts loads and unloads per worktree root. A stored copy depends only on the roots it uses. Losing one of them ends the copy for good, even when the same path loads again: a root's count only goes up and is never removed.

Oracle calls and selection replies also check that the session still uses the checkout the connection was bound to. The file tools use the same check after their own stricter one.

- The check compares the worktree roots, not the session. My first version compared the session too, and a new session on the main checkout then had every Oracle call refused.
- A session that moved into, out of, or to another worktree is refused. So is one whose worktrees aren't known yet.
- The check runs after the stored copy is validated, because the validation is the only step that waits. A session that moves in the meantime is caught.

I looked at every other user of the store's count. The lookup resolver, the per-connection cache, and automatic selection each compare the session, its worktrees, and the workspace roots themselves. Context Builder's review target has its own authorization and never used the count.

## Tests

Each test failed when I broke what it protects:

- `testScopeSnapshotFollowsOnlyItsOwnRoots` in `WorkspaceRootBindingProjectionTests` failed before the change with "another owner's worktree must not end this scope when it loads". It also failed when any unload moved every root's count, and when an unload removed a root's count.
- `testOracleAndSelectionRefuseACheckoutTheSessionLeft` in `BindContextFileAuthorityTests` failed with the count per root alone: the Oracle call went through. It also failed when the check ran only after a validation that passed, or only after one that failed.
- `testOracleAndSelectionKeepACheckoutANewSessionReads` in the same file failed when the session had to be the same, and when unknown worktrees were accepted.

## Not covered

A connection whose own worktree unloads and loads again, for example after I switch the workspace away and back, still needs a new bind.

A file search that is running when its session moves finishes on the checkout it started on. The next call checks again.
