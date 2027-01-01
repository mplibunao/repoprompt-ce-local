# Run ledger: Git at a reused path, in the picker and after a window closes

Request: #723, #726, #724 · Plan: `git-checkout-picker-and-window-close-2026-12-31.md`

A running window should use the checkout that is at a folder now, its Git picker should gain and lose entries when checkouts appear or disappear, and a closed window should stop checking Git. The three changes are one stack in this order. The third ports upstream PR 1214.

Base: `main` at `bac1fc876`, build 92. The run started on `0958d53ca`, the port of upstream PR 1332. I rebased the first change onto build 92 without a conflict. The plan was written on build 90 (`5240655f0`). Of the files this run edits, only `GitService.swift` has changed since, which moved its later parts down by 16 to 36 lines.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Use the checkout on disk (#723) | done | pair · Orchestrate 1/3: 723 use the checkout on disk; engineer · Refactor: 723 use the checkout on disk | `fix(git): use the checkout that is at a folder now` |
| 2. Refresh the Git picker (#726) | pending | | |
| 3. Stop a closed window's Git status work (#724) | pending | | |

## 1. Use the checkout on disk (#723)

- Decision: `GitService` and `VCSService` read the layout of a folder's checkout (its root, `.git` marker, Git directory and common directory) from disk for each command. Neither keeps a copy. `GitService` remembers only the folders where it found a checkout, at most 128 besides the ones that code maps use. Source: approved plan.
- Decision: the app refuses a command in a remembered folder without a checkout, because Git would go on with a repository in a parent folder. In a folder that never was a checkout, Git still searches the parent folders. Source: approved plan.
- Decision: a command compares its checkout with the disk again right before it starts, after its wait for a process slot. A refused command says that the checkout changed and asks to try again. Source: approved plan.
- Decision: a branch switch keeps the checkout it began with through all its commands. When the checkout changes before Git has switched, the message says to reload the branch list. After that, it says to check which branch the checkout is on. The app never undoes a switch. Source: approved plan.
- Decision: commands that name their Git directory themselves, such as the code map's object reads, aren't compared, and neither is a diff outside a repository. Source: approved plan.
- Decision, not in the plan: looking for the repository of a folder that lost its checkout finds none, also when a parent folder holds one. With the refusal alone, code maps would have treated such a folder as temporarily unavailable and asked again. Source: review finding, orchestrator judgment.
- Decision, not in the plan: once such a folder below another repository has a checkout of its own again, code maps check it again. `WorkspaceFileContextStore` otherwise treated it as a plain folder until a restart. The check reads the disk and doesn't start Git. Source: review finding, orchestrator judgment.
- Known effect: a folder below another repository that loses its own checkout has no code maps until it has one again, or until the app no longer remembers the folder, at the latest after a restart. Before, it used the repository above it. This follows from the rule that a parent repository doesn't take over a removed checkout.
- Decision: when the checkout changes while the app looks up the main worktree, the caller gets that error. The app still ignores other failures of the lookup, as before. Source: review finding.
- Decision: the refactor pass put the test for an outdated "no repository" answer in one function, and the bookkeeping of a Git change in one that takes the repository's identity. An observed checkout now knows its folder. Comparing the repository's identity and the kind of checkout is then enough. `cacheLayout(ofCheckoutAt:)` became `rememberCheckout(at:)`, because nothing caches a layout any more. Source: refactor review.
- Declined from the refactor review: a type with four states for a folder's checkout, which adds more code than it removes. Shared accessors for the common directory's path and for one test pattern save too little. The branch switch still gets the repository's identity next to the observed checkout, because there the type allows none and the alternatives need a branch that can't run. Source: orchestrator judgment.
- Evidence: 96 tests in 18 suites pass on the final code, and the app builds. This item adds or extends the tests that replace a linked worktree by another repository, look for a repository above a folder that lost its checkout, and bring such a checkout back.
- Evidence: what the first of them reads after the replacement, with the old code and with this change:

  | Read | Old code, worktree record kept | Old code, record removed | This change, both cases |
  | --- | --- | --- | --- |
  | Branch | the old worktree's | error | the new repository's |
  | Changed files | the old repository's file, and the new one as untracked | error | the new repository's file |
  | Git directory | the old worktree's | the old worktree's | the new repository's |
  | Switch to a branch of the new repository | refused | error | done |

- Evidence: with one part of the change switched off at a time, at least one test failed for each: the two services' reads from disk, the rule for a folder that lost its checkout, and the new check of such a folder.
- Not checked in this run: the change in the debug app.
