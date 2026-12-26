# Run ledger: Claude Code reconnects after a permission change during a reply (issue 527)

Request: #527 · Plan: `issue-527-claude-permission-change-mcp-reconnect-2026-12-26.md`

When I change the Claude permission setting while Claude Code runs a tool and then send a message, the app replaces the Claude Code process, and the replacement can't connect to the app's MCP server. The run gives the replacement a connection policy of its own, so the message gets its answer in the same chat.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The run's lease can install its policy again, finish early, and take that policy back | done | pair (Claude Code Opus) · Orchestrate 1/2: 527 lease and connection manager | `fix(mcp): let a run's lease install its policy again for a replacement process` |
| 2. Claude Code replacements use it | done | pair (Claude Code Opus) · Orchestrate 2/2: 527 Claude replacements use the lease | `fix(agent-mode): let Claude Code reconnect after a permission change during a reply` |

Terms: the **lease** is the object a run start creates to install the run's MCP connection policy and to wait up to 10 seconds for the first connection. A **helper** is the `repoprompt-mcp` process that Claude Code starts to reach the app's MCP server. A **policy** admits one helper of a run. A **steer** is a message sent while a reply is running. An **adopted turn** is a turn that Claude Code started itself and that the app shows as a reply.

## Decisions for the whole run

- Decision: the check that refuses a connection without a policy, `expected_pid_without_pending_policy`, doesn't change. The replacement gets a policy when the app replaces the process. Source: coordinator, who assigned this work and decides for the owner.
- Decision: the lease of the reply installs its policy a second time, through the installer and the "exactly one policy" check of the run start. A second lease would bring a second 10-second wait whose result can revoke the run. Section 10 of `2026-11-06-issue-119-port-1119-1153-codex-resume-recovery.md` records why that approach was taken out for Codex. Source: approved plan.
- Decision: only a deliberate replacement gets a policy: a settings change during a reply, and the next process after a failed resume. Source: approved plan.
- Decision: the lease finishes its decision about the run's route before the old process is detached, so an old wait can't revoke the replacement's policy. Joining a release that is in progress is new code in the lease. Source: approved plan and plan confirmation.
- Decision: a stopped, failed or abandoned replacement leaves no policy behind. A completed reply removes nothing: a policy that its helper didn't use expires after 60 seconds, or the next start's installation replaces it, as before this change. Source: plan confirmation.
- Decision: a cancelled installation can't affect a later run. Source: plan confirmation.
- Decision: at most about 170 lines of source, comments included, with no new type and no new debug hook. Source: plan confirmation.
- Not covered: when an earlier process of the run is still registered, the replacement gets no policy and the reply fails as it does on build 79. Source: plan confirmation.
- Differences from upstream: upstream `main` at `a93d9faf1` has a lease method of the same name, from upstream PR 1310, that works only while the run start still holds its lease. Its steer passes no lease, so the same sequence replaces the process without a policy there. This run uses the method after the release too, and adds the early finish. Source: read in the code.

## 1. The run's lease can install its policy again, finish early, and take that policy back

- Decision: the early finish runs the release itself when the run start hasn't begun it. The smaller version, which only signals and returns, isn't always safe: a wait that has already failed keeps its first result, and the later release then revokes the run. Source: orchestrator judgment, on a condition set in the plan confirmation.
- Decision: that release runs in a task of its own, so a cancelled caller also ends the wait as routed and the run keeps its route. Source: review finding.
- Decision: the installer does nothing in a cancelled task, for every provider. No caller relies on such an installation, because the lease already treats a cancelled run start as failed. Source: plan confirmation.
- Decision: an admission whose policy was removed while its connection was being reported ends with the reason `policy_removed` and sets no route. If the run was revoked at that moment, the reason used to be `stale_connection`. Source: approved plan.
- Evidence: `testReplacementPolicyAdmitsOnlyTheReplacement`, `testNoReplacementPolicyForALiveProcessOrAnEndedRun` and `testSettledLeaseKeepsTheReplacementPolicyUntilTheRunEnds` in `PersistedMCPRoutingIdentityTests` use real leases. Each failed before its part of the change existed, and each guard was taken out once to see its test fail. The suite passes with 25 tests, and `MCPWindowBootstrapReadinessTests`, `CodexMCPRoutingReadinessTests`, `ACPIntegratedAgentModeRunnerExecutionTests` and `ContextBuilderWindowAdmissionTests` pass.
- Not covered by a test: the run start beginning its release in the moment between the early finish's check and its own release. The code joins that release, but a test would need a new debug hook to force the order.

## 2. Claude Code replacements use it

- Decision: the chat keeps the lease of its last Claude run start after the reply ends, so a replacement during an adopted turn can use it. The lease refuses any other run. Source: approved plan.
- Decision: a replacement between two replies works as before. The next run start installs the policy for it. Source: approved plan.
- Decision: the policy is installed only when the old process has been retired, the reply is still current, and no other controller is attached. The last two are checked again after the installation, and the policy is removed when one of them no longer holds. Source: plan confirmation.
- Decision: a policy's ID is stored with its reply and read when that reply ends, so each ending removes only its own policy. After a failure the reply removes that policy. Stop ends the whole run through the lease. An adopted turn does the same after Stop or a failure, through the lease it captured at adoption. Source: plan confirmation.
- Decision: Stop while a retry's event listener is being set up keeps the retry from starting a process. Upstream `main` at `a93d9faf1` has the same check. Source: plan confirmation.
- Decision: when Agent Mode is hidden while the old process exits, the replacement starts without a policy, as on build 79. Ending the send at that point would leave the chat with a running reply and no process. Source: review finding.
- Evidence: `testSteerAfterAnEarlierSettingsChangeRestartsTheProcess`, `testHidingAgentModeDuringARestartKeepsTheReply`, `testSettingsChangeWaitsForTheRoutingDecision`, `testStoppedReplacementLeavesNoPolicy` and `testSteerWhoseRestartFailsToStartEndsTheRun` in `ClaudeProviderStartedTurnTests`, and `testFailedResumeRetriesOnceThenRestartsWithNotice` in `ClaudeIdleShutdownTests`. Each failed before its part of the change existed, and again when I took that part out. The fake Claude Code process now registers a process ID as the real one does, so installing the policy before the old process has exited fails the tests as well.
- Size: 170 added lines of source in both items, comments included, with no new type and no new debug hook.
- Deferred: a real Claude Code process hasn't run this yet. The live checks are part of the pull request.
- Deferred, older than this change: hiding Agent Mode clears the launch settings that the app remembers for each chat, so the next message restarts Claude Code although no setting changed. Read in the code, not tried.
- Deferred, older than this change: when Claude Code itself cancels an adopted turn, its process keeps running while the app removes the run's MCP route. Read in the code, not tried.
