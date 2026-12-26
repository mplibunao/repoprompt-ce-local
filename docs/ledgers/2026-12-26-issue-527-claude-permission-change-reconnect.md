# Run ledger: Claude Code reconnects after a permission change during a reply (issue 527)

Request: #527

When I change the Claude permission setting while Claude Code runs a tool and then send a message, the app replaces the Claude Code process, and the replacement can't connect to the app's MCP server. The run now gives the replacement a connection policy of its own. The message gets its answer in the same chat.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The lease can finish its wait early and install the policy again | done | pair (Claude Code Opus) · Orchestrate 1/2: 527 lease and connection manager | `fix(mcp): let a run's lease install its policy again for a replacement process` |
| 2. Claude Code replacements use it | done | pair (Claude Code Opus) · Orchestrate 2/2: 527 Claude replacements use the lease | `fix(agent-mode): let Claude Code reconnect after a permission change during a reply` |
| 3. Keep later replies working after a cancellation or failed retry | done | Codex · outside review, round 2 | `fix(agent-mode): keep Claude cleanup from affecting the next reply` |

Claude Code starts a **helper**, `repoprompt-mcp`, to call RepoPrompt tools. At the start of a run, a **lease** installs the MCP connection policy and waits up to 10 seconds for the first connection. I can **steer** a reply by sending a message while it runs. When Claude Code starts a turn itself, the app shows that **adopted turn** as a reply.

## Decisions for the whole run

- Decision: the lease of the reply installs its policy a second time, through the installer and the "exactly one policy" check of the run start. A second lease would bring a second 10-second wait whose result can revoke the run. Section 10 of `2026-11-06-issue-119-port-1119-1153-codex-resume-recovery.md` records why that approach was taken out for Codex. Source: approved plan.
- Decision: only a deliberate replacement gets a policy: a settings change during a reply, and the next process after a failed resume. Source: approved plan.
- Decision: finish the routing wait before detaching the old process. If the lease has already started its release, wait for that to finish too. Source: approved plan and plan confirmation.
- Decision: remove the unused policy when a replacement stops, fails or is abandoned. After a completed reply, an unused policy expires after 60 seconds unless the next start replaces it first. Source: plan confirmation.
- Decision: a cancelled installation can't affect a later run. Source: plan confirmation.
- The plan confirmation allowed about 170 added source lines for the first two items. The outside review allowed another 45 for item 3, including comments. The same restrictions on new types and debug hooks apply to all three items.
- Not covered: when an earlier process of the run is still registered, the replacement doesn't get a policy and the reply fails as it does on build 79. Source: plan confirmation.
- Upstream PR 1310 added `reinstallPolicyForReplacementProcess`. On upstream `main` at `a93d9faf1`, it works only while the run start still holds its lease. Upstream passes no lease on a steer. This fix lets a steer finish the wait early and lets the lease install a policy again after release. Source: code comparison.

## 1. The lease can finish its wait early and install the policy again

- Decision: the early finish runs the release itself when the run start hasn't begun it. The smaller version, which only signals and returns, isn't always safe: a wait that has already failed keeps its first result, and the later release then revokes the run. Source: orchestrator judgment, on a condition set in the plan confirmation.
- Decision: that release runs in a task of its own, so a cancelled caller also ends the wait as routed and the run keeps its route. Source: review finding.
- Decision: the installer does nothing in a cancelled task, for every provider. No caller relies on such an installation, because the lease already treats a cancelled run start as failed. Source: plan confirmation.
- Evidence: the three replacement and release tests in `PersistedMCPRoutingIdentityTests` exercise real leases in process. Each failed before its part of the change existed, and each guard was taken out once to see its test fail. The suite passes with 25 tests, and `MCPWindowBootstrapReadinessTests`, `CodexMCPRoutingReadinessTests`, `ACPIntegratedAgentModeRunnerExecutionTests` and `ContextBuilderWindowAdmissionTests` pass.
- Not covered by a test: the run start beginning its release in the moment between the early finish's check and its own release. The code joins that release, but a test would need a new debug hook to force the order.

## 2. Claude Code replacements use it

- Decision: the chat keeps the lease of its last Claude run start after the reply ends, so a replacement during an adopted turn can use it. The lease refuses any other run. Source: approved plan.
- Decision: a replacement between two replies works as before. The next run start installs the policy for it. Source: approved plan.
- Decision: wait for the old process to retire. Before and after installation, check that the reply is still current and no other controller has attached. If either check fails after installation, remove the policy. Source: plan confirmation.
- Decision: pair the replacement policy ID with the attempt that installed it. Capture that ID when the attempt ends. Stop and a failed adopted turn end the whole process run. Source: plan confirmation.
- Decision: Stop during listener setup prevents the retry from starting. Upstream `main` at `a93d9faf1` has the same check. Source: plan confirmation.
- Decision: keep build 79's behavior when Agent Mode is hidden while the old process exits. The app still starts the replacement without a new policy. Ending the send there would strand the reply. Source: review finding.
- Evidence: `testSteerAfterAnEarlierSettingsChangeRestartsTheProcess`, `testHidingAgentModeDuringARestartKeepsTheReply`, `testSettingsChangeWaitsForTheRoutingDecision`, `testStoppedReplacementLeavesNoPolicy` and `testSteerWhoseRestartFailsToStartEndsTheRun` in `ClaudeProviderStartedTurnTests`, and `testFailedResumeRetriesOnceThenRestartsWithNotice` in `ClaudeIdleShutdownTests`. The recording runtime simulates process starts and replies. The hidden-view test is a control for build 79. It catches an early return that would strand the reply.
- The first two items added 170 source lines, including comments, with no new type or debug hook.
- Deferred: a real Claude Code process hasn't run this yet. The live checks are part of the pull request.
- Deferred, older than this change: hiding Agent Mode clears the launch settings that the app remembers for each chat. The next message restarts Claude Code even when the settings haven't changed. Read in the code, not tried.

## 3. Keep later replies working after a cancellation or failed retry

The outside review led to these decisions.

- When Claude Code cancels a reply and keeps the process running, end just that reply. Remove its unused replacement policy and keep the lease usable for the next reply. This applies to host messages and adopted turns. Stop and a failed adopted turn still end the process run.
- If a retry fails before the first send, finish releasing the lease before publishing the failure. The next message can reuse the process run immediately.
- Check the draft and row before sending another message after Stop. Record the click time and match each process to its chat. Keep build 79 predictions separate from the observations on build 78.

I ran the following tests in `ClaudeProviderStartedTurnTests` against `d0df3a4e2` before applying the fixes. All three failed.

| Test | What failed |
| --- | --- |
| `testProviderCancellationKeepsTheLeaseForTheNextAdoptedTurn` | After the first adopted turn ended and cleanup finished, the replacement on the next adopted turn started without a policy. |
| `testLateCleanupAfterProviderCancellationKeepsTheNextMessageRunning` | After a host reply or adopted turn ended, I held cleanup until the next message had started. Releasing it removed that message's policy and ended its wait. |
| `testLateCleanupAfterFailedResumeLeavesTheNextStartAlone` | After both resume attempts and the fresh start failed, I held cleanup until the next start. Releasing it removed the new policy and ended the new wait. |

With the fixes, all 100 tests passed in `ClaudeProviderStartedTurnTests`, `ClaudeIdleShutdownTests` and `PersistedMCPRoutingIdentityTests`. The delayed cases check that the next message keeps the same policy ID and continues waiting until the test signals success. The next adopted turn gets one answer after the permission change.
