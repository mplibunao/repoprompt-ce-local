# Run ledger: Port upstream PRs 1167 and 1637, a cancelled Claude Code Oracle request stops its own process

Request: #423 · Plan: `port-1167-claude-oracle-cancel-stops-process-2026-12-25.md`

Re-implement upstream PR 1167 (upstream commit `adb170dae`) by hand, so that cancelling a Claude Code Oracle request stops the `claude` process it started, even while that process is still starting. Upstream PR 1637 (upstream commit `ba7dc2b7e`) is ported with it, because 1167 sends a Claude Code request that is cancelled while its process is alive through cleanup polling, which busy-loops without it.

Base: `main` at `4e38c8e04`. The work started on `5a8238b5e`. The commits in between don't touch any file of this branch, and the move had no conflicts.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The provider stops its own child on cancel (1167) | done | pair · Orchestrate 1/3: port 1167 provider stops its own child | `fix(claude-code): stop the claude process of a cancelled Oracle request` |
| 2. Cleanup polling keeps its interval in a cancelled task (1637) | done | engineer · Orchestrate 2/3: port 1637 cleanup polling interval | `fix(process): keep cleanup polling at its interval in a cancelled task` |
| 3. Independent review of the branch | done | Codex reviewer · Orchestrate 3/3: independent review of ports 1167 and 1637 | `fix(process): reap a child that exits during the last cleanup sleep`; `test(process): make the cancel tests fail when the child survives` |
| 4. Live checks and pull request | pending | | |

## Decisions made before the run

- Decision: port 1167 now. The November 6 assessment in `docs/ledgers/2026-11-06-issue-4-claude-oracle-liveness.md` still holds for a child the runner has registered: the caller's disposal stops it. It doesn't hold while the child is starting, because disposal finds nothing to stop and `CLIProcessRunner.run` doesn't check again. Source: approved plan.
- Decision: 1637 goes in this pull request, as its own commit after the 1167 commit. Without it, 1167 would put a busy loop on `main` for each Claude Code request cancelled while its process is alive, until the process is gone, for up to about 3 s. One pull request also needs one full check and one set of reviews for the cancel handler that both changes touch. Source: coordinator, changing the approved plan, which had left 1637 out.
- Decision: the branch isn't stacked on `port/2270-claude-code-model-discovery`, which changes another part of `ClaudeCodeProvider.swift` and merges first. Source: approved plan.

- Decision: an early design review, by a model that didn't write the plan, found the design sound and asked for two changes: a written design for 1637, and a test that calls `CLIProcessRunner.run` directly. Both were added to the plan before the code was finished. Source: design review, accepted.

## 1. The provider stops its own child on cancel (1167)

- Decision: `ClaudeCodeProvider`'s completion passes `cancelChildOnTaskCancellation: true` to `CLIProcessRunner.run`, as upstream does. The runner's cancel handler no longer sends SIGTERM itself. It cancels the drain, retires stdin, and cancels the wait task, which then signals and reaps the child. The wait task may already have reaped the child when the handler runs, and the handler can't tell. Source: approved plan.
- Differences from upstream PR 1167:
  - The provider's init also takes a `configService`, so tests don't write launch configs under the home directory.
  - `CLIProcessRunnerTestHooks` gains `beforeProcessRegistration`, which `run` awaits between adopting the child's pipes and registering the child. Upstream's tests wait until the child is running, which doesn't force the cancel to come before registration, and #423 is about that time.
  - `terminateChild` stays, because `runStreaming` and `cancelAll()` still use it. Upstream deleted it.
  - The provider runs the completion in its own task, where upstream's `streamMessage` awaited it on the consumer's task. This was so before the port.
  - The doc comment on `completeMessage` said that a cancel doesn't stop a running child. It now says that it does.
  - Upstream's normal-completion test isn't ported. `OracleTransportActivityPropagationTests` covers parsing, and `ProviderTransportActivityTests` covers the order of the results. No unit test runs an ordinary reply through the provider from start to end. Item 4's live check will cover that.
- Tests added: `ProviderTransportActivityTests.testClaudeCancellationBeforeRegistrationStopsChildAfterDisposalMissesIt`, `ProviderTransportActivityTests.testClaudeCancellationDuringAnswerStopsChildWithoutDisposal`, and `CLIProcessRunnerPipeLifecycleTests.testCancelledRunStopsChildAndThrowsCancellation`. No test was renamed or removed.
- Evidence, before the fix: with only the hook and the init parameters in place, both Claude tests failed on their last check, in the run and in the automatic repeat of failed tests: "a child registered after its request was cancelled and disposed of kept running" and "cancelling the request left its child running". The checks before it passed, so the child was running and disposal had missed it.
- Evidence, after the fix: `ProviderTransportActivityTests` 9 of 9, with the two Claude tests at 0.15 s and 0.01 s; `CLIProcessRunnerPipeLifecycleTests` 8 of 8; `OracleTransportActivityPropagationTests` 14 of 14.
- Evidence: the direct `run` test can't fail before the fix, because `run` already honored the option. Its failing evidence is a throwaway run without the two cancel checks that follow the child's exit, one in `run` and one in `completeMessage`. It failed with "the cancelled run returned status 143 instead of throwing".
- Decision: the Claude tests don't count launches. A cancelled attempt can't start a second child, so the count could never fail. The same throwaway run was repeated with a fixture child that exits 1 on SIGTERM, which the provider treats as worth a retry. In the second Claude test, `run` returned that status to the cancelled completion, and 6 s later, past the first retry delay, one child had been started. In the first, the signal ended the child before it could choose its exit status (143, not retried), also with one start. Three things after the removed checks each stop a retry: the retry delay throws in a cancelled task, the loop checks for a cancel before each attempt, and `TaskSemaphore.acquire` refuses a cancelled task. The tests do run with the provider's own retry count, as the review asked. Source: orchestrator judgment; the design review had asked for the count.
- Limit: no test tells the smaller cancel handler from the old one, because both stop the child. Upstream says the same of its tests. The change rests on reading the code.
- Limit: the second Claude test can't prove that its cancel arrives after the cancel handler is installed. It proves that a cancel stops a running child without disposal, on either path. Source: implementing agent's review.
- Evidence: the implementing agent's two `context_builder` reviews ended with no findings. They led to two fixes: a clearer comment on the hook, and a teardown that cancels and awaits the direct `run` test's task when its setup fails.
- Decision: the refactor review's three optional suggestions weren't applied. Two would reshape the Claude test fixture, by starting the request inside it and by moving its state to the main actor. The tests were seen failing before the fix in their current shape, and the new shape wouldn't catch more. The third would build the provider's default configuration only when no runner is injected, which moves the init away from upstream's for an object that costs almost nothing to build. Source: orchestrator judgment.

## 2. Cleanup polling keeps its interval in a cancelled task (1637)

- Decision: `ProcessTermination` sleeps between cleanup polls on a one-shot Dispatch timer, because `Task.sleep` returns at once in a cancelled task. Only the three cleanup loops use it: `waitForExitUntil`, and the SIGTERM and SIGKILL loops of `terminateProcessGroup`. The two outer waits in `waitForTerminationStatus` keep `Task.sleep`, so that a cancel still wakes them at once. Source: approved plan, as upstream.
- Taken from upstream PR 1637: the timer helper, its three call sites, the DEBUG observer that counts polls, the corrected comment on `cancelAllBackgroundCleanup()` in `WorkspaceSwitchSessionProvider.swift`, and both tests.
- Left out or different:
  - The entry in upstream's `TaskLocalPayloadLayoutGuardTests`, a test the distribution doesn't have.
  - The `purpose:` argument of `ProcessLauncher.spawn`, which doesn't exist here.
  - Upstream's separate process test target. The tests are in `Tests/RepoPromptTests/Services/Process/`.
  - The tests run on the main actor, because XCTest can drop failures that an async test records elsewhere.
  - The group test's teardown stops signaling the process group once the group is confirmed gone. Upstream's teardown always signals it, and the group ID could belong to another process by then.
- Tests added: `ProcessTerminationCancellationTests.testCancelledWaitKeepsReaperPollCadenceForTermResistantRoot` and `ProcessTerminationCancellationTests.testCancelledGroupCleanupKeepsPollCadenceAfterRootReap`. They call `ProcessTermination` directly. A test through `CLIProcessRunner.run` would count no polls, because the runner waits in a detached task, which doesn't inherit the observer.
- Evidence, before the fix: with only the observer in place, both failed on the poll count: 1,506,179 polls against a limit of 120, and 102,880 against a limit of 40.
- Evidence, after the fix: both pass, in 2.3 s and 0.3 s. Ten suites that use the runner or `ProcessTermination` pass, 85 tests in all. `make dev-format`, `make dev-lint`, and `make guardrails` pass.
- Limit: the observer counts polls inside the helper. If the SIGTERM loop of `terminateProcessGroup` alone went back to `Task.sleep`, the group test would count only the SIGKILL loop and could pass. Upstream's test has the same limit.
- Evidence: the implementing agent's `context_builder` review found the teardown problem above, and its follow-up found nothing.
- Decision: the refactor review had three optional suggestions. Two were applied: a second cancel of the same watchdog was removed from the group test, and the comment on `cancelAllBackgroundCleanup()` was shortened. The third would drop the interval parameter from the timer helper and from `waitForExitUntil`. It wasn't applied, because it changes more of the shared cleanup code than upstream does and doesn't change behavior. Source: orchestrator judgment.

## 3. Independent review of the branch

- Decision: the reviewer was a Codex-backed model, because Claude models wrote the code. It read the full diff and both upstream diffs, and listed every difference from upstream. It found none that is wrong. Source: `CONTRIBUTING.md` step 4.
- Should-fix, accepted: a child that exits during the last sleep of its grace period was never reaped, because `waitForExitUntil` checked its deadline after the sleep and returned without another poll. The timeout path had this gap before. In a cancelled task the busy loop had hidden it by polling up to the deadline, so 1637 would have brought it in there. The loop now polls once more after the deadline. Upstream doesn't have this fix. `ProcessTerminationCancellationTests.testChildThatExitsDuringTheLastCleanupSleepIsReaped` covers it. Before the fix it failed with the child still there to reap: `waitpid` returned the child's ID instead of -1. The reviewer then found that the test's first version could pass without reaching that sleep, because its child could die from SIGTERM earlier. The child now ignores SIGTERM, the test ends it during the sleep and checks that it did, and the new version failed the same way before the fix.
- Should-fix, accepted: `testCancelledRunStopsChildAndThrowsCancellation` passed when the cancel never stopped the child, because the child ends by itself after 30 s. It now requires the run to end within 10 s of the cancel. With the line that cancels the wait task removed, it failed after 30.07 s.
- Should-fix, accepted: `testCancelledGroupCleanupKeepsPollCadenceAfterRootReap` recorded a surviving process group from a helper that runs off the main actor, where XCTest can drop the failure. The test itself records it now.
- Should-fix, withdrawn by the reviewer: the cancel handler no longer sends SIGTERM itself, so a parent process that exits right after the cancel could be reaped before the signal, and its descendants would then miss it. The wait task checks for a cancel before each poll, so the port moves that boundary only by the time between the check and the next `waitpid`. The same order was possible before.
- Nits, accepted: this ledger, the second commit message, and the pull request description said that every cancelled request goes through cleanup polling. Requests cancelled before the runner acquires its permit or between attempts don't. The ledger also overstated what upstream's tests and the existing tests cover, how the other callers differ, and how firm the 50 ms limit of the `cancelAll()` window is.
- Nit, declined: the group test's 15 s watchdog could signal a reused group ID if cleanup stalled for that long after the group was gone. The watchdog comes from upstream and is cancelled as soon as cleanup returns.

## 4. Live checks and pull request

- Evidence: `pr-ready` passed on `04eb1b0c4` for `origin/main..HEAD`, with `main` at `4e38c8e04`. It ran 2,249 root tests without a failure, lint, guardrails, and the app build. The one commit after it changes only this ledger.
- Evidence: two reviewers from outside this run each read `04eb1b0c4` against both upstream changes. Gemini Neon says merge, with no findings. GPT-6.3 Astra says merge, with no findings in the port and one defect outside it, which is the last finding below.
- Decision: `LAUNCH COUNT: withdrawn`, by Gemini Neon, which had asked for the count in the design review. The evidence is the throwaway run in section 1. The reviewer checked in the code the three things that stop a retry and agreed that the count could never fail.
- Decision: the one-second wait after SIGKILL and the exit code 0 of `waitForTerminationStatus`, both listed below, can wait. Source: both outside reviews.

## Findings outside the port

- Finding: `CLIProcessRunner.cancelAll()` can send SIGTERM after the wait task has reaped the child and before it has marked the child reaped. If the child's process group is empty by then, the signal goes to the old process ID. The window exists on `main`, and both ports keep it. After the group empties, it lasts until the next poll. Upstream PR 1637 makes that about 50 ms after a cancel, because the poll no longer returns at once, and a busy machine can delay it further. No issue was filed: macOS assigns process IDs in order, so another process could get that ID only after nearly 100,000 process starts in that time. Upstream's `cancelAll()` doesn't check whether the child was reaped at all. Source: orchestrator research, checked by the coordinator, with the length of the window corrected by the independent review.
- Finding: `ProcessTermination.terminateAndReapStatus` stops waiting 1 s after it sends SIGKILL. If the child hasn't exited by then, it reports the signal as the exit status, and nothing reaps the child later, so it stays a zombie until the app quits. The timeout path already reaches this code for every caller of the runner, and this port adds cancelled Claude Code requests. Upstream has the same code. Not fixed here, except for a child that exits just before the limit (section 3). Source: implementing agent's review, checked against the code.
- Finding: `ProcessTermination.waitForTerminationStatus` reports exit code 0 when something else has already reaped the child. The runner can't hit this, because its wait task is the only code that reaps its child. The shutdown in `ACPAgentSessionController` can, but it ignores the result once it is closing. Upstream commit `fa1558204` (upstream PR 968) throws `childOwnershipLost` instead. Not fixed here. Source: design review, confirmed in the code by both outside reviews.
- Finding: cancelling a Context Builder follow-up in an inactive workspace can leave `claude` running. `OracleHeadlessRuntime.swift:128` forgets the stream when the call ends, and only a timeout cancels it, so the provider never learns of the cancel. The defect is already on `main`, and this port doesn't touch that code. Filed as #476, with upstream PR 1598 as the fix. Source: GPT-6.3 Astra's outside review.

## Tests that cancel a shared-handler caller

The cancel handler in `CLIProcessRunner.run` serves every caller that passes `cancelChildOnTaskCancellation`. Before this branch, no test cancelled any of them.

| Caller | Tests that run it | Tests that cancel it |
| --- | --- | --- |
| Claude Code completion (`ClaudeCodeProvider`) | item 1's two Claude tests | item 1's two Claude tests |
| OpenCode support probe (`OpenCodeACPLaunchResolver`) | `OpenCodeACPLaunchResolverTests`, with a real child | none |
| Grok Build support probe (`GrokBuildACPLaunchResolver`) | `GrokBuildACPLaunchResolverTests`, with a real child | none |
| Grok Build one-shot request (`GrokBuildOneShotHeadlessAgentProvider`) | none | none |
| Cursor support probe (`CursorACPLaunchResolver`) | none | none |

All of these callers use the same handler, wait task, and cleanup, so item 1's tests cover those. `testCancelledRunStopsChildAndThrowsCancellation` calls `run` the way the last four do: without stdin, and without `cancelAll()` afterwards. It checks that `run` throws `CancellationError`, which the three probes and the Grok Build request rely on to report a cancel instead of an unsupported tool or a failed run. No test covers the cancel path from Cursor, OpenCode, or Grok Build down to `run`.
