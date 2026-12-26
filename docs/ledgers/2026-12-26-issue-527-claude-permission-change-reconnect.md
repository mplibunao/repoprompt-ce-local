# Run ledger: Claude Code reconnects after a permission change during a reply (issue 527)

Request: #527 · Plan: `issue-527-claude-permission-change-mcp-reconnect-2026-12-26.md`

When I change the Claude permission setting while Claude Code runs a tool and then send a message, the app replaces the Claude Code process, and the replacement can't connect to the app's MCP server. The run gives the replacement a connection policy of its own, so the message gets its answer in the same chat.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The run's lease can install its policy again, finish early, and take that policy back | done | pair (Claude Code Opus) · Orchestrate 1/2: 527 lease and connection manager | `fix(mcp): let a run's lease install its policy again for a replacement process` |
| 2. Claude Code replacements use it | pending | | |

Terms: the **lease** is the object a run start creates to install the run's MCP connection policy and to wait up to 10 seconds for the first connection. A **policy** admits one MCP connection of a run. A **steer** is a message sent while a reply is running. An **adopted turn** is a turn that Claude Code started itself and that the app shows as a reply.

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
- Evidence: `testReplacementPolicyAdmitsOnlyTheReplacement`, `testNoReplacementPolicyForALiveProcessOrAnEndedRun` and `testSettledLeaseKeepsTheReplacementPolicyUntilTheRunEnds` in `PersistedMCPRoutingIdentityTests` use real leases. Each failed before its part of the change existed, and each guard was taken out once to see its test fail. The suite passes with 25 tests, and the readiness, Codex routing, ACP runner and Context Builder admission suites pass.
- Not covered by a test: the run start beginning its release in the moment between the early finish's check and its own release. The code joins that release, but a test would need a new debug hook to force the order.
