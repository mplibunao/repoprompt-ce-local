# Run ledger: Port upstream PRs 1950 and 1492, shell output read to the end before it's used

Request: none · Plan: `shell-lookup-output-drain-2026-12-25.md`

Re-implement by hand upstream PR 1950 (upstream commit `77674cadf`) and the output drain from upstream PR 1492 (upstream commit `a247b803e`). The app runs the user's login shell to find a command such as `claude` and to capture the shell's environment. Both functions closed the shell's pipes, or used what they had read so far, before their readers had finished, so output could be lost.

Base: `main` at `4e38c8e04`. The run started from `5a8238b5e` and moved to the newer `main` before its first commit, without a conflict.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The shell lookup returns everything the shell wrote (1950) | done | pair · Orchestrate 1/2: shell lookup output drain (port 1950) | `fix(process): keep everything the login shell wrote during a command lookup` |
| 2. The environment capture parses complete output (1492) | done | orchestrator | `fix(process): parse the login shell's environment only once it's complete` |
| 3. Independent review of the branch | done | GPT-6.3 Astra · Branch review: port 1950 shell output drain | `test(process): fail instead of hanging when a shell drain never ends` |
| 4. Live checks and pull request | pending | | |

## Decisions made before the run

- Decision: the drain is built on the distribution's `PipeEndpoint` instead of upstream's `DispatchIO` reader. After the shell exits, an empty pipe is enough to finish. Upstream needs end-of-file, so a background process that the shell's startup files leave holding the pipe makes every upstream lookup wait 5 seconds and fail. The same setup works on `main` today. Source: approved plan.
- Decision: both pull requests go in this branch as separate commits. Upstream PR 1950 uses the `ShellOutputCapture` class that upstream PR 1492 added, and the environment capture has the same defect. Source: approved plan.
- Decision: taken from upstream PR 1492 are the `ShellOutputCapture` name and call pattern, the drain in `captureEnvironment` before parsing, one deadline for the shell and the drain, and the bounded wait after SIGKILL. Left out are its `DispatchIO` reader, its test closures for stderr and for the pipe closing, and its cancellation checks. With those checks, a caller waiting on a load that a refresh superseded would get a fallback environment instead of the captured one, and the drain doesn't need them. Source: approved plan.
- Decision: the text of the shell scripts in `runShellQuery` and `lookupViaInteractiveShell` doesn't change; this port changes only how their output is read. Source: user.
- Decision: the branch isn't stacked. `port/1167-claude-oracle-cancel-stops-process` also changes `CLIProcessRunner.swift`, in `run`'s cancel handler and just before a process is registered. This branch changes only the private `readOutput` function in that file. Whichever merges second is rebased. Source: instructions for this run.
- Evidence: on the development Mac (macOS 27.3, fish), no background process holds the login shell's pipes. With output piped and stdin at `/dev/null`, `-l -i -c env` took 0.53 s and 0.46 s and `-l -c env` took 0.30 s and 0.21 s, against 0.75 s and 0.30 s, and 0.29 s and 0.25 s, for the same shells running `true`.
- Decision: after an outside design review, two points of the approved plan changed. `Process` gets the pipes' writing `FileHandle`s and the app closes them right after launch, because adoption has already closed the read handles and `Process` isn't documented to accept a half-closed `Pipe`. And a drain whose pipe is empty when the deadline passes gets one last join of up to 1 second, because the reader may have taken every byte and still be waiting for end-of-file. Source: design review findings.

## 1. The shell lookup returns everything the shell wrote (1950)

- Decision: `CLIProcessRunner`'s read loop moved into `PipeEndpoint.readOutput`, so the runner and the shell capture share one. In `CLIProcessRunner.swift` only the body of the private `readOutput` changed. Source: approved plan.
- Decision: a lookup whose drain fails returns status 124 with no output, and a failed launch or pipe setup returns 127. `lookupViaInteractiveShell` already skips every nonzero status. Source: approved plan, following upstream.
- Evidence: each test was seen failing before its fix. With the old query, `testShellQueryReturnsOutputReadAfterShellExit` got 0 of 14 bytes. With a drain that needed end-of-file, `testDrainReturnsOutputWhileAnotherWriterKeepsPipeOpen` got nil. Before the last join was added, that test's expired-deadline case got nil.
- Evidence: deliberate breaks, each reverted. Retiring the pipe on the first check failed the first two tests. Never retiring an empty pipe failed the lingering-writer test, while the lookup test still passed, which shows that end-of-file still arrives. Returning the buffer at the deadline failed `testDrainPastDeadlineWithUnreadOutputReturnsNothing`.
- Decision: the review found that the lingering-writer test would still pass if every drain waited out its deadline. The test now also asserts that the drain finished before a deadline 5 seconds away, and it fails when the empty-pipe rule is removed. Source: review finding.
- Decision: declined, a cap on output that a background process keeps writing after the shell has exited. The reader already keeps everything written while the shell runs, no such process exists on the development Mac, and the deadline ends the capture. Source: approved plan and design review.
- Decision: a time limit that frees a held reader in the tests was declined here at first. Item 3 adds it.
- Decision: declined, a test that a failed launch doesn't wait for a held reader. Only a test holds a reader, so the app can't meet that case. Source: orchestrator judgment.
- Decision: the refactor review's three points were applied: shorter handling of a failed pipe setup, two `PipeEndpoint` methods made private, and one descriptor less in the lingering-writer test. Source: refactor review.
- Evidence: `ShellOutputCaptureTests` (3), `PipeEndpointTests` (1), `CommandPathResolverShellLookupModeTests` (2) and `CLIProcessRunnerPipeLifecycleTests` (7) pass, as do `make dev-format`, `make dev-lint`, `make guardrails` and `make dev-swift-build PRODUCT=RepoPrompt`.

## 2. The environment capture parses complete output (1492)

- Decision: `captureEnvironment` drains both pipes as the lookup does, with one deadline for the shell and the drain. Every failure still returns nil, so the cache falls back as before. The parsing, the retry without `-i`, the cache generations and the choice of fallback don't change. Source: approved plan.
- Decision: SIGKILL is sent only while the shell is still running. Upstream PR 1492 sends it unconditionally, and upstream PR 1950 added the check to the lookup only. Source: approved plan.
- Decision: the orchestrator wrote this item instead of a fresh agent, because it repeats the reviewed edit from item 1 and agent usage was limited that day. The branch review in item 3 is by an agent that wrote none of the code. Source: orchestrator judgment.
- Evidence: on the old code, `testEnvironmentCaptureParsesOutputReadAfterShellExit` got an empty environment, reported as a successful capture, instead of three variables. It passes with the fix.
- Decision: declined, an `#if DEBUG` guard around that test. The tests are only built in debug, and other test files use such helpers without a guard. Source: orchestrator judgment.
- Evidence: the review found no defect in the production code, and the refactor review found nothing to change.
- Evidence: `ShellOutputCaptureTests` (4), `make dev-format`, `make dev-lint`, `make guardrails` and `make dev-swift-build PRODUCT=RepoPrompt` pass.

## 3. Independent review of the branch

A Codex-backed reviewer that wrote none of the code compared the branch with both upstream diffs. It found no defect in the production code and confirmed that `CLIProcessRunner` behaves as before the read loop moved. Nine differences from upstream were checked, and each one holds up:

1. `PipeEndpoint` and a blocking read thread replace `DispatchIO`, and an empty pipe after the exit is enough where upstream needs end-of-file.
2. `ShellOutputCapture.init` can throw. The lookup then returns 127 and the environment capture nil.
3. `ShellOutputCapture` has its own file.
4. `Process` gets the pipes' writing `FileHandle`s, and the app closes them right after launch.
5. A drain whose pipe is empty at the deadline gets one last join of up to 1 second.
6. `CLIProcessRunner`'s read loop moved into `PipeEndpoint`.
7. The environment capture checks that the shell is still running before SIGKILL.
8. The test hooks are `beforeStdoutRead` and `afterFirstStdoutCheck`. Upstream's hooks for stderr, for the start of the drain and for the pipe closing are left out.
9. PR 1492's cancellation checks are left out.

- Finding, fixed: a drain that waited without a limit would have hung the test run instead of failing it. Each test that holds a reader now frees it after 10 seconds and fails. The follow-up review found one test whose release was incomplete, and that is fixed too.
- Finding, fixed: a comment said that `CLIProcessRunner` waits for end-of-file. It keeps an empty pipe open for longer, and then retires it.
- Finding, recorded: the environment capture's 5 seconds start once the shell has launched, as on `main` and as upstream PR 1950 does for the lookup. Upstream PR 1492 starts them before the launch. Source: orchestrator judgment, accepted by the reviewer.
- Finding, withdrawn by the reviewer: a drain that starts after its deadline still gets one join of up to 10 ms. It can only return complete output.
- Finding, withdrawn by the reviewer: no test covers an unfinished stderr in the environment capture. Stderr is used only for a debug log line there, so no caller would get a wrong result.
- Evidence: with an unlimited wait added to the drain, all four `ShellOutputCaptureTests` fail after about 10 seconds each time a reader is held, and the run ends. The change was reverted.
