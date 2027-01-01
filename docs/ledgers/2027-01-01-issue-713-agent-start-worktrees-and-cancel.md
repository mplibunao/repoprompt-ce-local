# Run ledger: agent starts, worktrees and cancellation

Request: #713, #704, #695 and #721 · Plan: `agent-start-worktrees-and-cancel-2026-12-31.md`

A refused `agent_run` start can leave a Git branch that blocks the corrected retry, valid starts can be refused, and a cancelled run can still send its message. This run fixes the four issues in a stack of four branches, one per item, in the order of the table.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Check parameters before creating a worktree (#713) | done | pair · Orchestrate 1/4; engineer · Refactor | `fix(mcp): check agent start parameters before creating a worktree` |
| 2. Save the Agent tab through two edits (#704) | done | pair · Orchestrate 2/4; engineer · Refactor | `fix(agent): save an agent start through two edits that interrupt it` |
| 3. Share a worktree's first load between starts (#695) | done | pair · Orchestrate 3/4; engineer · Refactor | `fix(worktree): share a worktree's first load between agent starts` |
| 4. Cancel the work that was there on arrival (#721) | done | pair · Orchestrate 4/4; engineer · Refactor | `fix(mcp): cancel agent work that hasn't begun yet` |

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

## 3. Share a worktree's first load between starts (#695)

- Cause: a lookup of a session's worktree that finds nothing installed prepares the worktree and replaces the session's earlier preparation. When two starts came from one tab at the same moment, the second lookup ended the first one with `staleUpdate`.
- Decision: equal lookups of one session wait for one another in `WorkspaceFileContextStore`. The first one installs the worktree, and the others use its installation. Lookups are equal if they have the same session, binding, and folders. Source: approved plan.
- Decision: a start that changes the binding, and a worktree created for a start, don't wait in this line. They replace an earlier preparation, as before. Source: approved plan.
- Decision: if the first lookup is cancelled, the next one takes over. If the binding was changed, released or unloaded in the meantime, all waiting lookups give up, and none of them loads the old worktree again. Source: approved plan.
- Decision: if the load fails, the lookups that were waiting fail with it. A lookup that comes while the failed one still cleans up starts over, so that it doesn't get an older failure. Source: approved plan for the first part, review finding for the second.
- Decision: the store unloads a worktree itself when it cleans up after a cancelled lookup. This doesn't end the lookups that wait, because the next one loads the worktree again. Source: orchestrator judgment, confirmed by a test. No other code unloads a worktree today, so the rule about unloading protects later callers.
- Decision: when a lookup has its worktree but can't build its result, it no longer releases an installation that other lookups use. Source: approved plan.
- Decision: the check for an installed worktree, which existed twice, is one function now. If the two copies had drifted apart, lookups would have displaced each other again. Source: refactor review.
- Evidence: before the change, the first of two starts was refused with `launch_source_unavailable` ("The Agent session worktree projection is unavailable"). The provider got the second message alone. The lookup refused it, before the start reached the admission. When the worktree was loaded already, all ten starts were accepted, sent two at a time.
- Evidence: a one-time run sent five starts at the same moment from a tab whose worktree wasn't loaded, and repeated that five times. With the change, all 25 were accepted on the first try and ran in the worktree. Without it, 22 were refused.
- Evidence: a one-time run made 2000 lookups in 400 rounds and cancelled, released or rebound them at random moments. Every lookup ended, and none was left waiting. In rounds that only cancelled lookups, every other lookup got its worktree.
- Evidence: 406 tests in twelve suites pass, among them `WorkspaceRootBindingProjectionTests` (22) and `AgentRunStartFromTabWorktreeTests` (8), and the product builds. In one-time runs, each part of the change was switched off alone. Each time the test for that part failed. The check for a start that is cancelled at the last moment has no test, and a one-time run shows it.
- Deferred, no issue yet: `unloadRoots` marks a folder as unloading only after it has waited for two caches. By reading, a load of the same folder that starts in between loses its configuration, and the next session that needs the folder is refused. The code was like this before. Marking the folder before the first wait would fix it.

## 4. Cancel the work that was there on arrival (#721)

- Cause: the cancel looked at the stored result of the last turn. If that turn was finished, it refused, although a new message already waited to begin. In other cases it lowered the flag for a pending start and reported success, but the message that had raised the flag went on and was sent.
- Decision: a cancel stops the work that the session had when the call arrived: an active run, a start that waits, a message to a saved chat, a Codex compaction, or a queued Codex message. It follows that work if it changes its state while the cancel waits, for example from a pending start to a run. Source: approved plan.
- Decision: work that came later isn't touched. The reply says what was stopped, what was left, and when a visible result belongs to an earlier turn. Source: approved plan.
- Decision: a cancel doesn't create a turn or a result of its own to confirm itself. An earlier fix (#171) had shown that such a result can hide a later run. Source: approved plan.
- Decision: an attempt that has no turn of its own, a start that was stopped before its turn or a `/compact`, no longer runs under the finished turn's epoch. Its stop was published as that turn's result, the store refused it, and the chat then showed `failed`. Source: review finding.
- Decision: a queued message of any provider that is withdrawn while the finished turn's result is published leaves no open turn in the store. The plan asked for this for Codex only. The decision before this one makes it necessary for every provider, because a stopped start no longer ends the finished turn's epoch: without it a caller could wait for a run that never comes. Source: review finding.
- Decision: a cancel refuses to stop a queued message's run once a later message waits behind it, because the stop would take both. The reply says so, and a second cancel stops both. Source: review finding.
- Decision: a typed message that is withdrawn goes back to the composer once, with its images and files. A message that came over MCP stays in the transcript as unsent. If its `steer` call is still running, it gets a refusal. Source: approved plan.
- Decision: the sender of a Codex message that waited behind a turn gets no refusal, unlike in the plan, because its call has already returned with "queued". The transcript shows the message as unsent. Source: implementing agent's judgment.
- Decision: the description of `agent_run` says what cancel stops. The input schema, the CLI help and the built-in workflow prompts stay as they are. Source: approved plan.
- Evidence: before the change, a cancel of a message that waited after a finished turn was refused with "The run is not currently active (status: completed) and cannot be cancelled", and Codex got the message. A cancel of a message to a saved chat answered "Run cancelled.", and the message was sent anyway. A cancel during the publication of a finished turn didn't return until the publication ended. Another cancel stopped a start that had come after it. All 14 cases of the new tests failed.
- Evidence: 699 tests in 22 suites pass, among them `AgentRunStartupSnapshotTests` (92), `AgentRunMCPToolServiceSteerResumeTests` (23), `MCPOracleCompletionPolicyTests` (125) and `AgentRunStartupTicketTests` (44), and both products build. In one-time runs, each part of the change was switched off alone, and each time at least one test for that part failed. Three guards for rare moments have no test: the one around the task slot, the one after a session registration is recovered, and the one for the owner of a start that isn't admitted yet.
- Evidence: the refactor after the review changed names, comments and shared helpers. The texts of the replies and the order of the checks stayed.
- Deferred, no issue yet: if a start is replaced while its turn is being set up, its turn stays open. If the next start is then cancelled before it has a turn of its own, a caller that waits for the first start waits until its timeout. Before this change, the cancel ended that wait. By reading, this needs two starts within a moment.
- Deferred, no issue yet: a message that reaches a running Codex turn between the arrival of a cancel and the stop goes back together with that turn, as before. The plan identifies an active run by its session, run and attempt, and such a message belongs to the same attempt.
- Deferred, no issue yet: a start that arrives while the app gives up control of a failed or cancelled start can be refused, as before.
