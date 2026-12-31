# Run ledger: which repository `git` and `manage_worktree` use

Request: issues #712 and #345, and the port of upstream PR 1434 (`e6eb098cd`) · Plan: `plans-91-1434-default-repository.md`

When a `git` or `manage_worktree` call doesn't name a repository, it should use the calling tab's only worktree, or else the workspace's first root. Before this run, it used the root that happened to load first. Items 1 and 2 fix bugs in the same functions and come before the port. The run is a stack of three branches, one per item.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Name the missing worktree (#712) | done | engineer · Orchestrate 1/3: name the missing worktree (#712) | `fix(mcp): name the missing worktree in git and manage_worktree` |
| 2. Bind and unbind from a tab with a worktree (#345) | done | pair · Orchestrate 2/3: bind and unbind from a worktree tab (#345) | `fix(mcp): bind and unbind worktrees from a tab that reads one` |
| 3. Choose the declared default repository, or refuse (the port) | pending | | |

The plan was approved on build 89. Build 90 changed three things in it:

- Decision: a call whose `context_id` conflicts with its connection's tab doesn't get new code or a test. Both tools refuse it since #763, and `BindContextFileAuthorityTests` covers it. Source: orchestrator check against build 90, confirmed by the coordinator.
- Decision: a tab's worktree that lost its Git link is recognized with `VCSResolvedRepo.isCheckout` from #766, not with a check of its own. Source: as above.
- Decision: item 1 doesn't call `requireBoundTab`, because the strict tab lookup from #763 already does. Source: as above.

Build 91 landed during the run, and the stack moved onto it without a conflict. It adds one case to item 1, which its section describes.

## 1. Name the missing worktree (#712)

- Decision: `MCPServerViewModel.requireRepositoryScope` refuses the empty view of an unusable tab, and both tools call it right after their lookup, before they read a selector. An earlier version of this fix was estimated at 83 added source lines. It also moved the file mutations onto a shared scope check, and it refused any view whose roots looked unavailable, which would have included a workspace without folders. This one adds 46 lines and leaves the mutations alone. Its tests grew out of the earlier version's. Source: approved plan.
- Decision: a missing folder is an invalid-parameters error with the file tools' text, because a retry can't help. For any other unreadable view, the error is internal and starts with `Retryable worktree_scope_unavailable`, the form that `agent_run` uses. Source: approved plan.
- Decision: for a client whose tab binding is out of date, `requireRepositoryScope` gives the refusal from #741, which asks for a new `bind_context`. Build 91 added that refusal for the file tools and left `git` and `manage_worktree` with their old texts, as the ledger of #741 says. Without this case, the new check would ask such a client for a retry, which can't help. Source: orchestrator check against build 91, confirmed by the coordinator.
- Decision: the test also calls `git` over the connection of a running agent that started before the folder was deleted. Source: review finding.
- Decision: `git` looks up the tab in front a second time for the refusal, because the tab can change after `executeDomainRead` tried. Artifacts are never recorded for that second tab. Source: refactor review.
- Evidence: 253 tests passed in ten suites on build 91, and the two new tests and the extended test of #741 passed in three more runs. Without the case of an outdated binding, the extended test failed for both tools with the retry text.
- Evidence: without the check in `git`, its calls from such a tab said "No VCS repository found in loaded roots" or "repo_key not found" again. Without the check in `manage_worktree`, `bind` said "No Git repository found in loaded roots". Without the lookup of the missing folder, every call got the retry text. Both new tests failed in the first two of these three runs. In the third, the deleted-worktree test failed and the retry test passed, because that run leaves the retry path alone.
- Evidence: the review ended without a finding to fix in the sources. A folder that is deleted right after a good lookup still gives the old error once, and the next call names its worktree. In the same way, one call can still ask for a retry if the window switches workspaces during the refusal itself. The next call asks for the new bind.
- Not done: a helper that finds the calling tab for both tools. `git` also needs the tab for artifacts, so the two places differ, and the helper would save about three lines. Source: refactor review.
- Evidence: the refactor loop took two rounds. The first led to the throwing check and to the separate artifact tab in `git`. The second left two comments to correct.

## 2. Bind and unbind from a tab with a worktree (#345)

- Decision: `bind` and `unbind` compare `repo_root` with each workspace root's own name and path first. Only then do they translate it and look among the folders of the calling tab. The approved plan compared translated paths of all roots, as upstream does. A path in the worktree could then match an unbound root that lies inside a bound one, and `unbind` could remove the wrong binding. Source: review finding.
- Decision: `WorkspaceLookupContext.logicalRoot(forLookupRoot:)` maps a worktree's folder back to the root that it replaces. `domainMutationPhysicalRootMappings` had the same rule inline and now uses it. Source: orchestrated agent's judgment.
- Decision: `transitionWorktreeBindings` runs `willCommit` after it has prepared the new roots and checked that nothing changed, and checks again afterwards, because `willCommit` can suspend. Source: approved plan.
- Decision: `bind` computes the label and color first and saves them last, and a refused change leaves the saved ones alone. The save merges them with the saved values again. Saving the first merge would undo a color that another call saved meanwhile. When two calls overlap, the binding can show the older color. Source: approved plan. The second merge is the agent's judgment, and the reviewers disagreed on it.
- Decision: `unbind` refuses if the session's bindings changed since it read them. Without this check, which the approved plan doesn't have, it could undo a branch switch or another `bind`. It's part of this item because the check before the commit point starts too late to see such a change. Source: review finding.
- Decision: the first version saved the label and color with a second function of the settings store. `bind` now uses `ensureWorktreeVisualIdentity` again, like `main`, so the store has one way to save them. Source: refactor review.
- Evidence: 450 tests passed in 14 suites on build 91, and the new tests passed in five more runs. Eight runs each removed another part of the fix, such as the mapping of the roots, the later commit point, the order of saving or one of the checks. The test for that part failed each time. In a ninth run with six of these parts removed, `bind` said that the change may have been applied, and the label of the refused call was saved.
- Evidence: a temporary test showed `create` with `bind=true` from both kinds of worktree tab. It binds under the workspace's root, and with a running agent it still creates the worktree and reports the failed binding as a warning.
- Size: 131 added source lines, against about 75 in the approved plan. The check in `unbind` and the split of the store's merge from its save account for most of the difference.
- Not done: passing `MCPDomainMutationCommitContext.willCommit` itself instead of a closure that calls it. The hosted runner uses an older compiler, and the conversion couldn't be tried with it. Source: refactor review.
- Not done, and the same before this run: `bind` without `label` replaces a saved label with the worktree's name.
- Evidence: the refactor loop took two rounds. The second left optional cleanups that weren't done: one helper to read the four label and color arguments in both functions, and sorting the bound roots once instead of once per root. Neither makes the fix clearer.
- Note: `main` already refused an invalid `color` before the commit point. That case of the refusal test guards the behavior and doesn't show the fix.
