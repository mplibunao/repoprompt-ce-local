# Run ledger: Git at a reused path, in the picker and after a window closes

Request: #723, #726, #724 · Plan: `git-checkout-picker-and-window-close-2026-12-31.md`

A running window should use the checkout that is at a folder now, its Git picker should gain and lose entries when checkouts appear or disappear, and a closed window should stop checking Git. The three changes are one stack in this order. The third ports upstream PR 1214.

Base: `main` at `bac1fc876`, build 92. The run started on `0958d53ca`, the port of upstream PR 1332. I rebased the first change onto build 92 without a conflict. The plan was written on build 90 (`5240655f0`). Of the files this run edits, only `GitService.swift` has changed since, which moved its later parts down by 16 to 36 lines.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Use the checkout on disk (#723) | done | pair · Orchestrate 1/3: 723 use the checkout on disk; engineer · Refactor: 723 use the checkout on disk | `fix(git): use the checkout that is at a folder now` |
| 2. Refresh the Git picker (#726) | done | pair · Orchestrate 2/3: 726 refresh the Git picker; engineer · Refactor: 726 refresh the Git picker | `fix(git): update the Git picker when a checkout appears or goes away` |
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

## 2. Refresh the Git picker (#726)

- Decision: the folder check that already runs looks for new and removed checkouts, without a new timer. It checks a folder found plain before by its markers on disk, without `jj root` or `git rev-parse`. A repository that only a command can find shows up when the folder is added again. Source: approved plan.
- Decision: a folder keeps the repository it was resolved to while its checkout is missing. It leaves the picker, and a repository in a parent folder doesn't replace it. Source: approved plan.
- Decision: a check collects its results aside and stores them all at once. It stores nothing if it was cancelled, if the folders changed, or if a newer check finished first. Source: approved plan.
- Decision: a removed selection moves to the first repository in workspace order, or to the first folder if none is left. A changed checkout in the selected folder causes one status read, also with Include set to None. Source: approved plan.
- Decision, differs from the plan: a changed checkout gets its number when the check stores it, not when the check starts. A status read that began during the check could otherwise pass for one of the new checkout. Source: review finding.
- Decision, not in the plan: the actor remembers which checkout the shown status is of, and the next check reads the status again if that isn't the checkout it finds. This replaced several special cases for cancelled and overlapping reads. Source: review finding.
- Decision, not in the plan: status reads count in the order in which they started. An older read that finishes late could otherwise bring back the branch from before a switch. Source: review finding.
- Known limit: `git init` in a subfolder whose parent repository was removed doesn't add it to the picker until the folder is added again, because a folder keeps its resolution. Source: approved plan.
- Known limit: when a check finds a replaced checkout while a branch switch in it finishes, the label can show the branch from before the switch until the next check.
- Outside this change: the periodic check doesn't notice a new repository that is nearer to a folder than the one it uses. It doesn't follow a switch between `jj` and Git either, or the removal of `.jj`. Source: approved plan.
- Decision: the refactor pass gave the actor one function that publishes a status and one that hands out numbers, and a parameter now says whether looking for a repository may run commands. Source: refactor review.
- Declined from the refactor review: a result type for a check, because the plan settles on an empty list. The reading part of a status refresh stays where it is, because the next item edits it. The actor's record of a checkout isn't merged with the one in `GitService`, which also holds the identity of `.git` on disk. A cache of path mappings saves too little. Source: orchestrator judgment.
- Evidence: 53 tests in 9 suites pass on the final code, and the app builds. This item adds nine tests and extends the builders they share.
- Evidence: what the picker's model shows when the periodic check finds the change, with the old code and with this change:

  | Change on disk | Old code | This change |
  | --- | --- | --- |
  | A second folder gets a repository | only the first one | both, in workspace order |
  | The last checkout is removed | the removed one, still selected, with its branch | no repository and no branch |

- Evidence: in each of 23 runs with one part of the change switched off, at least one check failed. Two of the runs also switched off the part that would have hidden the fault. The tests in this commit cover fourteen of the runs. Temporary checks, deleted afterwards, covered the other nine.
- Not checked in this run: the change in the debug app. `jj` isn't installed on this Mac, so a repository that only `jj` finds was checked by reading the code.
