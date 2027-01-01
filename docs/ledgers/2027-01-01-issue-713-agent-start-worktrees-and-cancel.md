# Run ledger: agent starts, worktrees and cancellation

Request: #713, #704, #695 and #721 · Plan: `agent-start-worktrees-and-cancel-2026-12-31.md`

A refused `agent_run` start can leave a Git branch that blocks the corrected retry, valid starts can be refused, and a cancelled run can still send its message. This run fixes the four issues in a stack of four branches, one per item, in the order of the table.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Check parameters before creating a worktree (#713) | done | pair · Orchestrate 1/4; engineer · Refactor | `fix(mcp): check agent start parameters before creating a worktree` |
| 2. Save the Agent tab through two edits (#704) | done | pair · Orchestrate 2/4; engineer · Refactor | `fix(agent): save an agent start through two edits that interrupt it` |
| 3. Share a worktree's first load between starts (#695) | pending | | |
| 4. Cancel the work that was there on arrival (#721) | pending | | |

- Decision: the stack starts at build 92 (`bac1fc876`), not at build 90, which the plan names. Source: coordinator.
- The code the plan names is still there. `AgentRunMCPToolService.swift`, `AgentMCPStartWorktreeCoordinator.swift`, `AgentMCPModelParameterSupport.swift`, `WorkspaceFileContextStore.swift`, `AgentTabSession.swift` and `CodexAgentModeCoordinator.swift` didn't change between the two builds. In `AgentModeViewModel.swift`, `WorkspaceManagerViewModel.swift` and `MCPServerViewModel.swift` the cited lines moved by at most 18. In `PromptViewModel.swift` the admission of a new Agent tab moved from line 3222 to 3313, and the dirty-state report from 5006 to 4797. In `OracleViewModel.swift` the cited lines moved up by about 70, and in `MCPOracleCompletionPolicyTests.swift` down by 396.

## 1. Check parameters before creating a worktree (#713)

- Decision: a start refuses every mistake in `model_parameters` that it can find without the checkout before it creates a tab or a worktree. OpenCode's choices can depend on the checkout's own `opencode.json`, so the start checks those after the worktree exists. Source: approved plan.
- Decision: if that later check refuses the start, the app keeps the worktree and its branch. The refusal names them and says how to reuse or remove them. Removing them could delete what another process has written there. Source: approved plan.
- Decision: the refusal suggests `worktree_id` only if `GitRepoTargetResolver` accepts that ID. In a workspace with only a folder of the repository, a start can't use a worktree outside that folder, and the refusal gives that reason instead. Source: a test that failed on the first version, then a review finding.
- Decision: a start that was sent into an existing tab leaves that tab on the new worktree, so the refusal says so. A start that someone cancels during the reuse check ends as a cancellation. Source: review findings.
- Decision: the advice passes `repo_root` to `manage_worktree`. Without it, a tab with another repository's worktree lists the wrong one. Source: orchestrator judgment, confirmed by a run.
- Evidence: 82 tests in four suites pass (`AgentMCPModelParameterSupportTests` 26, `MCPWorkspaceScopedCursorModelParameterTests` 28, `AgentRunStartFromTabWorktreeTests` 8, `AgentRunMCPToolServiceSteerResumeTests` 20), and the product builds. Twelve parts of the change were switched off one at a time, and the test that covers the part failed each time. With the check in its old place, the refused start left `feature/retry` behind, and Git refused the corrected one.
- Evidence: the refactor after the review kept every error text word for word, which one-time checks of the full texts confirmed.
- Evidence: in a temporary repository, the removal commands from the refusal removed a clean worktree and a branch whose name has a quote and a dollar sign. A start with the same name worked after that. Git refused to remove a worktree with a local change and to delete an unmerged branch.
- Deferred, no issue yet: if binding the new worktree fails, the start still returns its bare error without the worktree's path, as it did before this change.
- Deferred, no issue yet: many tests build an OpenCode snapshot by hand. A shared builder would touch tests outside this change.

## 2. Save the Agent tab through two edits (#704)

- Decision: the two saves that an agent start waits for, in a new tab and in an open one, may start over twice if the workspace changes before the write. Every other save keeps its one retry. Source: approved plan.
- Decision: the number of retries is an argument, `preparationRetryCount`, and the save's source name doesn't set it. Source: approved plan. Both saves go through one method, `saveForAgentAdmission`, so the number and its reason are in one place. Source: refactor review.
- Decision: a third change still refuses the start, so that a start can't wait for as long as someone types. Source: approved plan.
- Decision: a start goes through if its tab and session are in the saved file, also when the last attempt met another change. That check is older than this change and stays. Source: approved plan, raised again in the review.
- Evidence: 156 tests in four suites pass (`ConcurrentSameWorkspaceAgentRunAdmissionTests` 48, `AgentAdmissionRecoveryTests` 41, `PromptEditSaveTests` 57, `WorkspaceDuplicateCleanupTests` 10), and the product builds. With one retry, as before, a start that two edits interrupt is refused and nothing is dispatched, in a new tab and in an open one. With three retries for a start, or two for ordinary saves, the tests of those limits fail.
- Evidence: in one-time runs, a start whose file can't be written was refused without a dispatch, and the file didn't change. An edit during the write stayed unsaved, and the next save stored it.
- Deferred, no issue yet: some settings of the visible tab, such as its selected prompts, reach the workspace only when a save captures the tab. If one changes while a save is being prepared, the save starts over without it, and the workspace counts as saved until something else changes. Every save that starts over did this before. An agent start can now do it in its second attempt too, where it was refused before.
