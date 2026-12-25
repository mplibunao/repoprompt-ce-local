# Run ledger: port upstream PRs 1119 and 1153, fix #119

Request: issue #119; ports of upstream PR 1119 (`2de93911d`) and upstream PR 1153 (`9af5828ec`); assessment of issue #112 · Plan: `port-1119-1153-codex-resume-recovery-2026-11-06.md`

The run stops a Codex thread whose RepoPrompt MCP routing never confirmed from replacing a tab's saved conversation (upstream PR 1119), makes a tab with no saved thread start fresh instead of resuming an empty thread ID (#119), and makes an explicit `/compact` settle through the stall watchdog when its completion event is lost (upstream PR 1153). The distribution's Codex startup differs from upstream's (startup tickets and typed readiness outcomes from PR #114), so upstream's changes are adapted, not copied.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. #119 and narrow missing-rollout classifiers | done | pair · Orchestrate 1/4: #119 and missing-rollout classifiers | `fix(codex): start fresh when a tab has no saved thread identity` |
| 2. Route-owner validation plumbing | done | pair · Orchestrate 2/4: route-owner validation plumbing | `feat(codex): let a routing check confirm the route came from the Codex process` |
| 3. Staged start publication and startup claim | done | pair · Orchestrate 3/4 (stopped at usage limit); Codex GPT-6 Luna xhigh · Orchestrate 3/4 (cont.); Codex GPT-6 Luna high · Refactor: item 3 shared startup-identity predicate | `fix(codex): publish a started thread only after its routing is confirmed` |
| 4. Cold `/compact` settlement (1153) | done | Codex GPT-6 Luna xhigh · Orchestrate 4/4: cold /compact settlement (1153) | `fix(codex): settle /compact even when its completion event is lost` |
| 5. Checks, live debug-app runs, and pull request | done | Codex GPT-6 Luna xhigh · Independent review: port 1119/1153 + #119; Codex GPT-6 Luna xhigh · Review fix: auth-replay race regression test | `fix(codex): fail a managed-auth retry visibly when another startup holds the claim`; `docs(ledgers): add the run ledger for issue 119` |
| 6. Recheck fixes after the December rebase | done | Claude Code Opus 5.6 · recheck fix for PR #355 | `fix(codex): settle a new run turned away by another startup`; `fix(codex): report a closed connection during an idle command's start` |
| 7. Second recheck: exited process, replacement process | done; the replacement-process fix is removed in item 10 | Claude Code Opus 5.6 · recheck fix for PR #355 | `fix(codex): replace a controller whose process exited during its start`; `fix(codex): give a replacement Codex process its own MCP admission` |
| 8. Third recheck: failed sign-in refresh, suspended helper | done; the suspended-helper fix is removed in item 10 | Claude Code Opus 5.6 · recheck fix for PR #355 | `fix(codex): retire an exited controller when sign-in recovery fails`; `fix(mcp): keep a retired helper from settling a renewed routing wait` |
| 9. Fourth recheck: a retired helper's token | removed in item 10 | Claude Code Opus 5.6 · recheck fix for PR #355 | `fix(mcp): keep a retired helper's token from rejoining a renewed run` |
| 10. The lease renewal leaves this port | done | Claude Code Opus 5.6 · recheck fix for PR #355 | `revert(codex): take the MCP lease renewal out of this port` |
| 11. Request check for missing threads | done | Claude Code Opus 5.6 · recheck fix for PR #355 | `fix(codex): start fresh only when the resume request says the thread is gone` |

## Run setup

- Decision: adapt upstream's structure (a per-tab startup claim, a pending-start record, and a flag that defers publication on the existing recursive `ensureCodexNativeSession` call) instead of a new startup-context type and an extraction of the native-start path. `codexReadinessOutcomeAfterStartup` reads the thread from the controller, so the inner call can return `.ready` for an unpublished start. Source: approved plan, after a design critique checked both shapes against the code.
- Decision: SessionLinks (upstream's Overseer foundation) is not in the distribution. Its tests are re-homed in the existing Codex and MCP suites; the `beforeRoutingCleanup` hook on `MCPBootstrapLease.requireRouting` that 1119 relies on (added upstream with that work) is ported narrowly; the `ensureProviderInputCatalogReady` check inside that hook is dropped (no distribution equivalent). Source: approved plan.
- Decision: publication is deferred only when the routing wait runs (an active caller). An idle `/compact` or `/goal` keeps today's path, which matches upstream's idle compact (`forIdleNativeCompact`), and `/compact` adopts upstream's `allowMissingRolloutFallback: false` so it cannot publish an unrouted fresh thread. Source: approved plan.
- Decision: #119 is fixed at resume-candidate selection: with neither a thread ID nor a rollout path the next start is fresh; a path-only saved thread still fails as a resume. Reconnect-flag writers are unchanged. Source: approved plan; PR #114 named this fix.

## 1. #119 and narrow missing-rollout classifiers

- Decision: `codexResumeCandidate` returns no candidate when neither a thread ID nor a rollout path is saved, and otherwise resumes when a reconnect was requested or no controller holds an active thread (upstream 1119's broadened guard). The blank-ID fallback and the no-history shortcut are unchanged. A path-only saved thread still fails as a resume. Source: approved plan.
- Decision: the typed "failed to resolve rollout path" diagnostic is decided in one place and never falls through to the older text matching once its request, code, or path rules it out; a cancelled task never retries fresh. Source: upstream PR 1119.
- Decision: `StartupTestCodexController` wasn't extended, because its existing `startupError` and `startupHook` cover the five tests. Item 3 adds scripted outcomes for its own tests. Source: orchestrator judgment, implementer's report.
- Evidence: `testFailedFirstStartWithoutIdentityAllowsALaterFreshSend` failed on the unchanged code (second start target was a blank-ID resume, no turn sent) and passes with the fix. `testCancelledStartupDoesNotRetryMissingRollout` fails with the cancellation guard removed. 16 suites that use the startup fixture or drive a Codex start: 305 tests, 0 failures. `make dev-format`, `make dev-lint`, `make dev-swift-build PRODUCT=RepoPrompt` passed. Review and refactor reviews found nothing to change.

## 2. Route-owner validation plumbing

- Decision: the lease hook, the MCP ancestry check, the client PID accessor, the controller's `routingProcessID()`, and the coordinator's validator parameter follow upstream PR 1119 and upstream's pre-1119 lease hook. Nothing calls the hook or validator until item 3. Source: approved plan.
- Decision: the real-authority test is in `Tests/RepoPromptTests/MCP/Control/PersistedMCPRoutingIdentityTests.swift`, which already admits a real socket connection for an expected-PID run in a registered window. It adds a parent-PID case (the real Codex shape) and a no-expected-PID case (existing callers unaffected). Source: orchestrator judgment, implementer's report.
- Evidence: static trace says Codex's RepoPrompt MCP helper (`repoprompt-mcp`, launched by Codex as a stdio server) opens the bootstrap socket itself, the app records its kernel-observed PID at accept, and today's policy admission already requires that PID to descend from the recorded Codex app-server PID, so the new check should pass live. The new test fails at the unrelated-PID and missing-PID cases with the ancestry check removed. 12 lease, routing, and startup suites: 276 tests, 0 failures. Build, format, lint passed. Review and refactor reviews found nothing to change.

## 3. Staged start publication and startup claim

- Decision: the first agent (Claude Code Opus) stopped on its account's five-hour usage limit with the coordinator change mostly written and the tests partial; the item continued on Codex GPT-6 Luna (xhigh) from that uncommitted diff instead of waiting about 11 hours for the limit to reset. Source: orchestrator judgment.
- Decision: the policy-install condition is `(!policyAlreadyInstalled || (!deferPublicationUntilRouting && effectiveRunState.isActive))`, not upstream's `(!policyAlreadyInstalled || !deferPublicationUntilRouting)`. Upstream's idle compact never installs a policy, so its form is safe there. Here an inactive caller's inner recursion would install a second lease. The active event-stream restart (`policyAlreadyInstalled: true` from outside the lease block) still gets its own lease. Source: implementer's judgment, checked by the orchestrator.
- Decision: the warm (no transport start) branch releases the startup claim before its tool-tracking await and rechecks identity, claim, and pending start afterwards, because holding the claim across that await blocked a successor start in `CodexStartupSettlementTests`. Source: implementer's judgment.
- Decision: the implementer's review found two races and both were fixed with tests: warm readiness could report a replacement controller ready while its route was still pending (`testWarmReadinessDoesNotAdoptReplacementWhileItsRouteIsPending`), and a send could drain child-run waiters before the claim rejected it (now checked before the drain and again after). Source: review finding.
- Decision: refactor loop applied a shared `codexStartupIdentityIsCurrent` predicate (run, attempt, controller instance, generation) for staging, commit, readiness, the routing hook, and the post-suspension recheck, and removed an unused fixture queue. Declined, because each mirrors upstream PR 1119's shape and doesn't change the plan's outcome: removing the unreachable no-routing-wait branch, making `CodexNativeSessionStartResult`'s fields non-optional, and merging the two routing-failure cleanup sequences. Source: refactor review, orchestrator judgment.
- Decision: the item-3 implementer stalled about an hour after its full-suite run finished. A steer telling it the result restarted it. Source: coordinator instruction.
- Evidence: before the fixes, the two race tests failed (child-wait drain called once; warm readiness returned `.ready` while the route was pending), and disabling staging made `testUnroutedFreshFallbackKeepsTheSavedConversation` fail by overwriting the saved thread. Full root suite passed before the review fixes (daemon job, exit 0); afterwards the six affected suites passed, and after the refactors the five startup suites passed (94 tests). Build, format, lint passed.

## 4. Cold `/compact` settlement (1153)

- Decision: ran on Codex GPT-6 Luna (xhigh) because the Claude Code account was still over its usage limit. Source: coordinator instruction.
- Decision: `beginCodexCompaction` creates the lazy run service before the attempt starts, then arms the stall watchdog. The compaction-start-failure rollback re-evaluates the watchdog after restoring the previous run state. `/compact` passes `allowMissingRolloutFallback: false`, matching upstream's idle compact, so it can't publish an unrouted fresh thread over the saved one. Source: approved plan, upstream PR 1153.
- Evidence: `testColdCompactionWithoutEventsCompletesThroughTheWatchdog` (run service not yet created, no provider events, two scripted starts because idle recovery reconnects before settling) times out with the watchdog arming removed and passes with it. `AgentRunStartupSnapshotTests`, `CodexMCPRoutingReadinessTests`, `CodexStartupSettlementTests`, `CodexThreadBindingReadinessTests`, `AgentRunMCPToolServiceSteerResumeTests` passed; build, format, lint passed. Review and refactor reviews found nothing.

## 5. Checks, live debug-app runs, and pull request

- Evidence: the debug app built from `6a17ae901` with `make dev-smoke-launch`; the launch's smoke stopped while window 1 was still restoring its saved workspace, and `make dev-smoke` then passed against the same app. With Codex (`engineer` role in the debug profile, GPT-6.1 Sol Medium): a fresh start with route-owner validation completed and its `get_file_tree` call ran; after `agent_manage stop_session`, a follow-up resumed the same thread (it quoted the previous reply) with no fresh-thread notice; after relaunching the debug app, `/compact` steered through MCP into the restored session settled `Completed`, and a later send ran its tool. Production RepoPrompt CE was not stopped or relaunched.
- Decision: the route-owner live gate passed, so PID validation stays in. Source: approved plan.
- Decision: #119's first-start failure wasn't reproduced live. No setting forces one; the `REPOPROMPT_CODEX_EXECUTABLE` override could, but the daemon launches the debug app with `open -n`, which passes no environment, and launching it outside the daemon would bypass the shared live-app lock. `testFailedFirstStartWithoutIdentityAllowsALaterFreshSend` is the evidence. A `/compact` typed in the composer and a compaction with a lost completion event weren't run live either. Source: orchestrator judgment.
- Decision: the independent review (engineer review template, Codex, against `c4b5abfed..6a17ae901`) found that another startup could take the claim while managed-auth recovery's refresh was suspended, so the pending turn was reported handled and dropped. That rare race now fails the run with a "Send it again" error instead of adding recovery logic, and settles only the run that started the recovery (a second review round caught the successor-run case). `testManagedAuthRetryFailsWhenCompetingStartupClaimsBeforeReplay` covers it and fails with the old behavior. The classifier table gained a -32601 case. The final review round found nothing. Source: review finding.
- Decision: the per-item refactor gates are the branch's refactor pass. Source: `CONTRIBUTING.md`, step 4.
- Deferred: the other refresh-failure branches in `attemptManagedCodexAuthRecovery` (`requiresUserLogin`, `executableUnavailable`, no controller after refresh) finalize without `expectedOwnership`, so a run that replaced the recovering one during the refresh could be settled by them. They predate this branch. See Parked decisions.

## 6. Recheck fixes after the December rebase

A review on 2026-12-25, after the branch was rebased onto `main` at `1ab0f1490`, found two defects in this port.

- Finding: a new run turned away because another startup held the tab's startup claim ended without a result. In a test, an MCP caller's poll then reported the previous run's `Run cancelled.`, and the session store stayed at `running`. When the claim was taken after the send had marked the session running, the tab also stayed `running`. Source: review finding, confirmed by the new test.
- Decision: such a run reaches exactly one failed result with the startup-in-progress message, and a send into an active run is still rejected without ending that run. Source: coordinator instruction.
- Decision: `sendCodexNativeMessage` returns `.failed` for a new attempt, and the runner's existing `settleRejectedInitialAttemptIfUnsettled` commits it. The message stays in the transcript with its error, and attachments return to the composer, as for every other failed start. Rejected: committing on `.preDispatchRejected`, which left a failed turn that contained only the error, because the view model then moved the message to the composer, including an MCP caller's. Also rejected: settling through `rejectCodexStartup`, whose `finalizeCodexRun` call resets tab-wide Codex state the other startup is using and can retire its controller. Source: implementer's judgment, from a throwaway probe of the first alternative and from reading the code for the second.
- Decision: the send flushes buffered command output before it returns `.failed`, because the terminal commit is refused while a finished turn's background command has output waiting. Source: implementer's judgment.
- Finding: when Codex's connection closed during an idle `/compact` or `/goal` start, the command reported that the session had changed instead of the connection error. A start whose controller was cleared now also accepts a cleared run ID. Source: review finding.
- Evidence: `CodexStartupSettlementTests/testNewRunTurnedAwayByAnotherStartFailsOnce` covers a claim held before the send and a claim taken during it, and `CodexThreadBindingReadinessTests/testIdleCommandReportsTheErrorOfAStartWhoseConnectionClosed` covers the closed connection. Both fail with only the source changes reverted. With the changes, eight startup, routing, snapshot, and steer suites passed: 141 tests, 0 failures. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. Neither fix was run in the debug app.
- Deferred: managed-auth recovery and the transport-closed fallback can cancel their own task and leave the run `running`. `main` behaves the same way, so that is a separate change. Source: coordinator instruction.

## 7. Second recheck fixes

Two more reviews on 2026-12-25 confirmed the fixes in section 6. They also found the defects below. The last one is also on `main` and stays as it is.

### A Codex process that exits during a start

- Finding: when the Codex process exited during the first `thread/start`, the tab kept a controller in the `terminated` state. The next send reused it, so every retry failed with `invalidLifecycleState("terminated")`. Source: review finding, confirmed by the new test.
- Decision: retire the exact controller that failed, keep the saved identity, let the original send report its own error once, and keep competing recovery suppressed. Source: coordinator instruction.
- Decision: `CodexStartupFailure.retiresFailedController`, which already retired a controller whose response didn't name a thread, now also covers a lost process, a failed transport write or read setup, and a controller that refuses a start because of its lifecycle state. The existing `invalidateCodexControllerForReconnect` call does the retirement. Source: implementer's judgment, from the errors that a start can throw once its transport is lost.
- Evidence: `CodexThreadBindingReadinessTests/testSendAfterTheProcessExitsDuringAStartGetsANewController` covers a tab with a saved thread and a tab without one. The exit is simulated: the fake controller ends its event stream, throws `.processNotRunning`, and refuses later starts. The test fails with only the source change reverted, because the second send reuses the exited controller. It didn't cover an exit followed by a failed sign-in refresh, which section 8 fixes.

### A Codex process that replaces another during one start

Superseded by section 10, which removes the code described here. Kept for the record.

- Finding: one start can launch a second Codex process, after a second resume timeout or after managed authentication is refreshed. The replacement used the first process's MCP bootstrap lease, which consists of an MCP policy that admits one connection and expires after 60 seconds, and a routing waiter that could already hold the first process's result. The replacement's MCP helper was then refused, or the route-owner check rejected the route, and the send failed. Source: both reviews, confirmed by the new test.
- Decision: port upstream PR 1263 (`2aea5510e`) and renew the lease on both paths. Source: coordinator instruction. Upstream renews it only after a resume timeout.
- Decision: the lease block in `ensureCodexNativeSession` passes a `renewLeaseForReplacement` closure to its inner call. The closure cancels the old lease, waits for its cleanup, and acquires a new lease for the same run. Around each wait it checks that the run, attempt, controller, startup claim, and managed-session fence are unchanged, and otherwise stops the start as cancelled or superseded. Source: upstream PR 1263, adapted to this branch's typed readiness outcomes.
- Decision: when a run's route is removed explicitly, `cleanupRunRoutingState` in `MCPConnectionManager` reports the lost route before it returns. The guarantee covers that removal only, not a policy application that finishes or rolls back later. The report used to run in a detached task, which could fail the routing waiter that the renewal had just registered. In a throwaway measurement on an idle machine, the report was late in 28 of 400 rounds and failed the new waiter in 5. Source: implementer's judgment, from that measurement.
- Left out of upstream PR 1263 in this round: generation identifiers on routing waiters (implementer's judgment) and its changes inside `applyPendingPolicyIfAvailable` (coordinator instruction, which excluded admission rules). A later review showed that both are needed, and section 8 ports them. The `forIdleNativeCompact` guard and upstream's test suites don't exist here, so the tests are written in the existing suites.
- Evidence: `CodexMCPRoutingReadinessTests/testReplacementProcessIsAdmittedAndRoutedOnItsOwn` covers both paths and fails on both without the source change. `PersistedMCPRoutingIdentityTests/testRevokedRunRoutesAReplacementHelperOnTheSameRun` revokes the route 300 times, because a report from the detached task usually still arrives in time. Without the source change it failed at round 18, but the old report can win every round, so that failure is likely and not certain. The 300 rounds check revocation only. The last step applies one replacement policy through the debug entry point, with no earlier application in flight.

### Setup timeouts counted as resume timeouts

- Finding: a timeout in a setup request that precedes `thread/resume`, such as `skills/extraRoots/set`, counts as a resume timeout. Two in a row replace the saved conversation with a fresh thread. Source: review finding.
- Decision: leave the code alone, because `main` at `1ab0f1490` has the same defect. The fix was conditional on this branch making it worse. Source: coordinator instruction.
- Evidence: a throwaway test that timed out `skills/extraRoots/set` on two sends gave the same result on this branch and on `main`: two starts that targeted the saved thread, then a fresh thread that replaced the saved one, with the notice "Codex couldn't resume the previous thread after repeated timeout. Started a fresh thread." The functions that classify and count the timeout are identical on both. Neither failed start needs to have sent `thread/resume`, because the setup request comes first. The test didn't wait for MCP routing. When a run does, the code on `main` saves the fresh thread before the route is confirmed. This branch replaces the saved conversation only after the fresh start succeeds and the route is confirmed.
- Upstream today: its `main` at `694291949` still labels these setup timeouts as resume timeouts, but upstream PR 1457 (`5bc142a27`) removed the automatic fresh start after a timeout, and with it the renewal from upstream PR 1263. The conversation is kept, and the user is told that no new thread was started. The distribution doesn't have upstream PR 1457.

### Checks

- Evidence: with both fixes, 13 startup, routing, snapshot, steer, stop-session, and Claude provider suites passed: 247 tests, 0 failures. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. Neither fix was run in the debug app.

## 8. Third recheck fixes

A review of section 7's commits on 2026-12-25 accepted the teardown change and withdrew the setup-timeout finding. It found the two defects below.

### An exit followed by a failed sign-in refresh

- Finding: when the Codex process exits during a start with authentication text in its error output, the start refreshes the managed sign-in. If the refresh returned `.requiresUserLogin` or `.executableUnavailable`, that guidance replaced the exit error before the retirement check. The exited controller stayed installed, and the next send failed with `invalidLifecycleState("terminated")`. Source: review finding, confirmed by the extended test.
- Decision: use the controller's own error for the retirement decision, and show the user the authentication guidance. If the refresh starts a replacement and that start fails, the replacement's error is used for both. Source: coordinator instruction.
- Evidence: `CodexThreadBindingReadinessTests/testSendAfterTheProcessExitsDuringAStartGetsANewController` now also covers `.processExited` with authentication text and each unsuccessful refresh result. Without the source change, both new cases fail because the second send reuses the exited controller.

### A suspended policy application and a renewed lease

Superseded by section 10, which removes the code described here. Kept for the record.

- Finding: while the first helper's policy application was suspended, the lease could be renewed for the same run. When the application resumed, it could fail the new routing wait through its rollback, or resolve it through its late success notification. Source: review finding, confirmed by the new test.
- Decision: port the rest of upstream PR 1263 (`2aea5510e`): a generation identifier for each routing waiter, passed with the application's observation, success, and rollback signals, and an ownership claim in `applyPendingPolicyIfAvailable`. The identifier is new only when registration creates a new wait. Registering a run that already has one keeps it. The application records its claim after it looks up the connection's current run and before it looks up the waiter, and checks the claim after each later wait until its route is committed. Source: coordinator instruction.
- Decision: the claim is recorded where upstream records it, after the run lookup and the affinity checks, and not when the policy is reserved, as the review suggested. A connection that those checks refuse would otherwise displace another application of the same run, which would change who is admitted. After the lookup, the application stops if its one-shot reservation is gone. Upstream PR 1263 doesn't have this check. Source: implementer's judgment.
- Decision: admission rules are unchanged. Every policy that production code installs for an agent run is one-shot, and a one-shot application whose policy was revoked was already refused when it tried to use the policy. It is now refused earlier. Source: implementer's judgment, from the callers of `installClientConnectionPolicy`.
- Evidence: `PersistedMCPRoutingIdentityTests/testSuspendedPolicyApplicationCannotSettleARenewedLeasesRoutingWait` renews a real lease while an application is held at each of two debug hooks, before its route is installed and after its route is committed. Without the source change, the first application always reports its connection to the new wait and returns the wrong rejection. Its rollback also fails that wait, but from a detached task that can finish after the assertion. The second application always resolves the new wait early. At this commit the test ended before any reconnect with the retired helper's token, which section 9 covers. The lookup has no hook, so a throwaway probe added one: without the reservation check the new wait failed, and with it the replacement helper's route resolved the wait.
- Still different from upstream PR 1263: the renewal also covers managed-auth recovery and returns typed outcomes (section 7), explicit route removal reports before it returns (section 7), and the reservation check above is extra. Upstream's ownership check after publishing the tool catalog is left out, because there is no wait at that point here. Its explicit check of the selected provider is left out, because a provider switch replaces the controller, which the renewal does check. The `forIdleNativeCompact` guard is left out as section 7 says. Source: coordinator instruction for managed-auth recovery, the review for the provider check and the compaction guard, and implementer's judgment for the rest.

### Checks

- Evidence: with both fixes, the 15 startup, routing, snapshot, steer, stop-session, bootstrap, and provider suites that use this code passed: 299 tests, 0 failures. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. Neither fix was run in the debug app.

## 9. Fourth recheck fix

Superseded by section 10, which removes the code described here. Kept for the record.

A review of section 8's commits on 2026-12-25 confirmed both fixes and accepted where the claim is recorded and what is left out of upstream PR 1263. It found one more defect in the same code.

- Finding: a policy application that was suspended at its routed notification added its session token's association with the run after it resumed. If the lease had been renewed meanwhile, revocation had already cleared that association. Once the replacement helper had used its policy, a reconnect with the retired token could take over the run and end the replacement's connection. Upstream PR 1263 has the same ordering. Source: review finding, confirmed by the extended test.
- Decision: publish the association in `applyPendingPolicyIfAvailable` right after the policy is consumed, before the routed notification can suspend, so that a later revocation clears it. The generation check and the admission rules are unchanged. Source: coordinator instruction, as the review proposed.
- Decision: the two later calls that record the connection's window stay where they are. After a revocation the connection has no run, so they can't restore the association. Source: implementer's judgment, from reading `setConnectionWindowMapping` and `updateRoutingRecordForConnection`.
- Evidence: `PersistedMCPRoutingIdentityTests/testSuspendedPolicyApplicationCannotSettleARenewedLeasesRoutingWait` now reconnects with the retired helper's token after the replacement is routed. Without the source change, the second case fails because the reconnect takes the run. The test also delivers a late failure directly with the retired wait's generation, so it no longer depends on when the detached rollback runs. With the generation check removed from `MCPRoutingWaiter`, that assertion fails.
- Evidence: the 15 suites listed under section 8's checks passed: 299 tests, 0 failures. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. The fix wasn't run in the debug app.

## 10. The lease renewal leaves this port

A review of section 9's commit on 2026-12-25 confirmed that fix. It also found further races in the shared MCP routing code when a run's lease is revoked and renewed during an attempt.

- Decision: take the lease renewal out of this port, with the fixes that exist only because of it: the generation identifiers, the ownership claim, the earlier publication of the token association, and their tests. The renewal becomes a separate port of upstream PR 1263 with its own plan. The reconnect and tab-repair paths weren't written for a lease that is renewed during an attempt, and each of four review rounds found a narrower race there. Source: coordinator, 2026-12-25.
- Decision: the port keeps the fix for a controller whose process or connection was lost during a start, including when a sign-in refresh then fails (sections 7 and 8), and both fixes in section 6. Source: coordinator, 2026-12-25.
- Decision: the change that made `cleanupRunRoutingState` report a lost route before it returns is removed too, because no remaining fix depends on it. A new attempt after the failed controller is retired starts a new process run with its own run ID, so a late report for the old run can't reach that attempt's wait. A send that reuses a live controller, or a recovery within a run, can keep the run ID. Source: implementer's judgment, from `ensureCodexNativeSession` and from the run IDs in the probe below.
- Decision: accept that a send fails once when a start replaces the Codex process after the first process's helper had routed. The replacement's helper is refused on both this branch and `main`. If `main` reads the first helper's stored routing success before it expires, it sends the turn anyway, so the turn runs without RepoPrompt tools, and after a second resume timeout it also replaces the saved thread. A visible failure that keeps the conversation is better, and it matches the comment in `main`'s code that a child without RepoPrompt tools must not reach its first turn. Source: coordinator, 2026-12-25, from the table below.

### What the user sees when a start replaces the Codex process

"Main" is `main` at `d50b9c9ab`. Every row is the send that replaces the process. In the timeout rows, an earlier send had already timed out once.

| Path | This port | Main |
| --- | --- | --- |
| Second resume timeout, first helper had routed, its route signal still stored | Fails: "Codex startup failed: MCP routing was not confirmed for this run." Saved thread kept | Sent without RepoPrompt tools on a fresh thread, which replaces the saved one |
| Second resume timeout, first helper had routed, its route signal expired | Fails with the same message. Saved thread kept | Fails with the same message. Saved thread replaced |
| Second resume timeout, first helper never connected, its policy expired | Fails: "Codex startup failed: MCP routing timed out before a child connection was observed." Saved thread kept | Fails with the same message. Saved thread replaced |
| Sign-in refreshed during the start, first helper had routed, its route signal still stored | Fails: "Codex startup failed: MCP routing was not confirmed for this run." Saved thread kept | Sent without RepoPrompt tools on the saved thread |
| Sign-in refreshed during the start, first helper never connected, its policy still valid when the replacement's helper joins | Sent with RepoPrompt tools | Sent with RepoPrompt tools |

- Evidence: a throwaway probe measured every row on both versions, and the send after it. That next send went out with an admitted helper in every row. On this port it started a fresh thread after a second resume timeout, and it resumed the saved thread after a send that failed following a sign-in refresh. No run stayed `running` after a failure.
- Limits of the probe: the Codex processes, helper sockets, leases, helper admission, and route-owner query were real. Codex's thread replies were scripted. The two expiries were simulated by removing the stored signal or the policy.
- Not known: which of the first two rows is typical. The stored signal and the resume request both last 120 seconds, so `main` sends only if it reads the signal in its routing check before the signal expires. Starting the replacement before then isn't enough. A slow sign-in refresh can also outlast the signal, or the 60 seconds that an unused policy stays valid.
- Not known: how often a sign-in refresh replaces the process after its helper has routed.
- Evidence: `CodexMCPRoutingReadinessTests/testRoutingFailureAfterResumeTimeoutsKeepsTheSavedTupleAndLaterSendStartsFresh` stays. It shows that a replacement whose route is never confirmed leaves the saved thread in place, and that the next send targets a fresh thread. Neither fresh start in the test gets a route, so only the probe showed the next send succeeding.

### Deferred

- The lease renewal goes to a separate port of upstream PR 1263 (`2aea5510e`), with sections 7 to 9 and these two review findings as its inputs. Upstream PR 1263 has the same orderings. Source: coordinator, 2026-12-25.
  - A reconnect that is already in progress when the lease is revoked can finish after the renewal and displace the replacement helper, or its delayed success signal can settle the new routing wait.
  - A tool call that is outstanding on the retired helper's connection can bind that connection to the run again, over the replacement.
- One finding of that review concerns code on `main` that this port doesn't change, and it is handled outside this pull request.

### Checks

- Evidence: with the renewal removed, these 15 suites passed: 296 tests, 0 failures. `CodexMCPRoutingReadinessTests`, `CodexThreadBindingReadinessTests`, `CodexStartupSettlementTests`, `CodexIntegratedRunExecutionAdapterTests`, `AgentRunStartupSnapshotTests`, `AgentRunStartupTicketTests`, `AgentRunMCPToolServiceSteerResumeTests`, `AgentManageStopSessionTests`, `PersistedMCPRoutingIdentityTests`, `MCPWindowBootstrapReadinessTests`, `MCPExportWatchdogIntegrationTests`, `MCPReadAutoSelectionRecoveryIntegrationTests`, `ACPIntegratedAgentModeRunnerExecutionTests`, `ClaudeIdleShutdownTests`, and `ClaudeProviderStartedTurnTests`. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. Nothing in this section was run in the debug app.

## 11. Request check for missing threads

- Finding: the rule that starts a fresh thread when Codex can't find the saved one accepted the text "no rollout found for thread id" from any request. Pull request #376 can send `thread/turns/list` during a resume. If only that request failed with this text, the fresh thread would replace a saved thread that had just resumed. Source: first recheck of this port, in its section on pull request #376.
- Decision: a failed request authorizes a fresh start only if it is `thread/resume` or `thread/memoryMode/set`, the two requests in a start that name the saved thread. The rollout-path rule already had this limit, and it now covers every text rule. Errors that don't come from a request are judged by their text as before. Source: coordinator instruction, confirmed from the requests that `CodexNativeSessionController` sends.
- Evidence: a new row in `CodexThreadBindingReadinessTests/testMissingRolloutFallbackIsNarrow` sends the text from `thread/turns/list`. It fails without the change. With it, six Codex startup, binding, routing, snapshot, and ticket suites passed: 103 tests, 0 failures. `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` passed. This branch doesn't contain pull request #376, so the two weren't tested together.

## Parked decisions

- Should an issue be filed for the pre-existing `attemptManagedCodexAuthRecovery` refresh-failure branches that finalize without `expectedOwnership`? Options: file an issue, or leave it. Recommendation: file an issue. Blocks: nothing in this run.

## #112

The port doesn't fix #112. A silent compaction now settles `Completed` through the watchdog instead of staying `running`, and a reconciled snapshot with `latestTurnStatus: completed` still settles `Completed`; `finalizeCodexRun` has no assistant-output check, so a user turn that completes without output is reported as before. #112's next step is still a live capture.
