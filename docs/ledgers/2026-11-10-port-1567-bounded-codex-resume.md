# Run ledger: Port upstream PR 1567, bounded Codex resume history

Request: none · Plan: `port-1567-oversized-codex-resume-2026-11-10.md`

Re-implement upstream PR 1567 (squash commit `d17409d48`, closing upstream issue 1562) by hand: on Codex app-server 0.164.0 or newer, resume a thread without its full history, read ordinary snapshots as one 32-turn metadata page, page to the end only for Stop, and load full items only for the watchdog's native-tool probe of the latest active turn.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Wire contract: fixture, schema test, doc note | done | engineer · Orchestrate 1/3: port 1567 wire contract | `fix(codex): declare bounded thread history in the app-server contract` |
| 2. Snapshot model and bounded resume | done | pair · Orchestrate 2/3: port 1567 snapshot model and bounded resume | `fix(codex): resume Codex threads without loading their full history` |
| 3. Reads, native-tool probe, and Stop | done | pair · Orchestrate 3/3: port 1567 reads, probe, and Stop | `fix(codex): bound Codex snapshot reads and page Stop's active-turn check` |
| 4. Checks and integration hand-off | done | orchestrator | `docs: record the port 1567 run ledger` |
| 5. Live check and pull request | done | orchestrator | `docs: record the port 1567 live check` |
| 6. Watchdog killed a running command | fix replaced by item 7 | implementation sub-agent | `fix(codex): keep the watchdog from killing a command Codex is still running` |
| 7. Watchdog reattached other silent turns | fixed for probes that succeed, completed by item 8 | implementation sub-agent | `fix(codex): keep the watchdog from reattaching a silent turn Codex reports active` |
| 8. Watchdog discarded an active reply when the page failed | fixed, live check pending | implementation sub-agent | `fix(codex): keep a silent turn when the watchdog's page request would fail` |
| 9. Small items from the two final reviews | done | implementation sub-agent | `fix(codex): count a watchdog probe as progress only when the thread is active` |

## 1. Wire contract: fixture, schema test, doc note

- Decision: the `thread/resume` and new `thread/turns/list` fixture entries re-type upstream's two hunks. A JSON comparison against upstream's entries shows them identical. `path` joins `thread/resume`'s `maySend` because the controller already sends it. Source: approved plan.
- Decision: the fixture floor stays 0.159.0, and the schema-gate doc's count sentence and version-contract bullets stay unchanged, because #357 edits those lines. The new "Bounded thread history" section sits after "Bounded contract". Source: approved plan.
- Evidence: `make conductor-selftest` passes. `Scripts/check_codex_app_server_schema.py` against throwaway installs of Codex CLI 0.159.0 and 0.164.0 prints "Checked: 46 methods, 207 parameter paths, 111 response paths" for both. A `git merge-tree` of the three files against #357's head (`221bd0d09`) is clean. The implementing agent's review and the refactor review found nothing.
- Deferred: once #357 lands, the doc's count sentence understates the projection. Update it when this branch is next rebased onto `main`.

## 2. Snapshot model and bounded resume

- Decision: the runtime gate, 32-turn page, `hasCompleteTurnMetadata`, page parsing and item-authority rules, validators, and the bounded resume sequence follow upstream, with the plan's adaptations: identity through `threadIdentity(in:)`, and a deadline error worded "timed out after" with a nil code, so `CodexAppServerClient.isTimeoutError` classifies it and hook-trust restoration's fresh-thread fallback doesn't trigger on it. Source: approved plan.
- Decision: a resume response with no thread identity is returned unchanged, so each caller rejects it with its existing error (`threadBindingResponseMissingThreadID(.resume)` at startup, `invalidResponse` in hook-trust restoration). A response naming a different thread throws `invalidResponse` on every runtime. Source: approved plan.
- Decision: the single-turn condition for native-tool item authority counts the page's own turns, which is the plan's wording, where upstream counts the parsed turns. The two agree whenever the page has a `data` array. Source: implementing agent's judgment, accepted by the review.
- Decision: the tests assert "only `thread/resume` sent" and "one fallback page" from a lock-protected request log, because a check inside the request closure can't catch a missing or repeated request. Source: implementing agent's judgment.
- Evidence: five ported tests in `CodexBoundedThreadSnapshotTests` pass, as do `CodexNativeSessionControllerInterruptTests` (2) and `CodexThreadBindingReadinessTests` (9); `make dev-format`, `make dev-lint`, and `make dev-swift-build PRODUCT=RepoPrompt` pass. The implementing agent's review, its follow-up, and the refactor review found nothing.

## 3. Reads, native-tool probe, and Stop

- Decision: on 0.164.0 or newer, an ordinary rich snapshot is `thread/read` without turns plus one 32-turn metadata page. The watchdog's native-tool probe instead fetches a `limit: 1, itemsView: full` page, and only while the thread is active, so a completed turn is never hydrated. Item 8 replaces this for an active paginated thread, where the probe doesn't request a page. Stop keeps its lifecycle shortcut. Otherwise it pages every turn's metadata inside one 5-second budget shared with `turn/interrupt`, and doesn't send `turn/interrupt` after a repeated cursor, a malformed page, an unknown turn status, a thread change, cancellation, or an exhausted budget. Source: approved plan and upstream.
- Decision: the bounded read's deadline check uses `remainingControlPlaneTimeout`, so its error is classified as a timeout, where upstream's own message isn't. Source: approved plan.
- Decision: the `unknown-status` case puts a known active turn beside the unknown one, so a missing status check would send an interrupt rather than fail differently. Every test asserts the exact request sequence except the Stop deadline case, which asserts a timeout and no `turn/interrupt`, because under load the 5 ms budget can run out before the first page request. Source: implementing agent's judgment.
- Evidence: `CodexBoundedThreadSnapshotTests` (15 tests and the plan's `page-over-limit`, `thread-rebound`, `lifecycle-appeared`, and bounded-read timeout variants), `CodexNativeSessionControllerInterruptTests` (2), `CodexThreadBindingReadinessTests` (9), `CodexStartupSettlementTests` (10), and `CodexMCPRoutingReadinessTests` (6) pass. A throwaway mutation check removed four behaviors (the unknown-status rejection, the lifecycle recheck, metadata-only idle probes, the read's deadline check) from a scratch copy of the controller, and each failed exactly its own test. The implementing agent's review, its follow-up, and the refactor review found nothing.
- Deferred: `refreshActiveTurnForInterruptIfPossible` has no caller, so its new coverage guard has no test.

## 4. Checks and integration hand-off

- Evidence: on the branch tip after item 3, `make dev-format` doesn't change any file. `make dev-codex-schema-check` (Codex CLI 0.166.0) and `Scripts/check_codex_app_server_schema.py` pinned to 0.159.0 and 0.164.0 each print "Checked: 46 methods, 207 parameter paths, 111 response paths". `git merge-tree` against the heads of #357 (`221bd0d09`) and #355 (`68d0517f0`) is clean. The `pr-ready` result is in the pull request description.
- Decision: the branch is pushed before its debug-app run, and the live check runs on the integrated debug build after it's rebuilt with this branch, because work threads in this run don't build or relaunch the debug app. Source: the dog-food run's rules.

## Live reproduction before the port

- Decision: the second workload round ran 100 shell calls instead of the plan's repeat of 48. Codex stores at most 65,536 bytes of each command's output in the rollout, so the first 48 calls produced a 3,243,747-byte legacy resume response, and another 48 would have stayed under the 8,388,608-byte line limit. Source: orchestrator judgment from the measured per-item cap.
- Evidence (2026-11-10, integrated debug build `c0c21c70d`, bundled Codex 0.164.0): a Codex Agent Mode session (session A) recorded a marker phrase, then ran 48 and 100 separate shell calls that each printed 262,144 bytes. A standalone Codex 0.164.0 app-server, given only a scratch copy of the session's rollout, answered a legacy `thread/resume` with 9,852,640 bytes (two turns) and a bounded resume (`excludeTurns`, 32-turn `notLoaded` page) with 37,073 bytes, for the same thread ID.
- Evidence: after stopping session A's agent process, a follow-up message asking for the marker failed with "Codex native resume failed: Request timed out after 120.0s". No new rollout appeared, and session A's rollout didn't change.

## 5. Live check and pull request

- Evidence (2026-11-10, integrated debug build `91a34a7f3`: `main` with the open pull requests except #355, including #357 and this branch at `f82c198f6`, with bundled Codex 0.164.0): after the relaunch, session A, whose resume had timed out on the earlier build, was asked for the marker again. The resume completed and the agent answered with the marker. The original rollout grew from 10,640,311 to 10,648,776 bytes, no new rollout appeared, and the transcript doesn't show a fresh-thread notice.
- Evidence: a follow-up turn made one RepoPrompt `get_file_tree` call and one shell command, and both completed. A turn running `sleep 120` was cancelled through `agent_run`: Codex recorded the turn as aborted with reason `interrupted`, the `sleep` process ended, and the next turn ran a shell command normally. This exercised Stop's lifecycle shortcut, not the paging path.
- Evidence: `make dev-smoke` against the running debug app passes.
- Not verified live, covered only by unit tests: Stop's paging when no lifecycle turn is known, malformed pages, cursor cycles, unknown statuses, deadlines and cancellation, the fallback page for a resume response without one, the native-tool probe's item-authority rules during a real stall, runtimes from 0.149.0 to 0.163.x, and a single active turn larger than 8 MB.

## 6. Watchdog killed a running command

- Finding (2026-12-25, debug build `0042e051b`, bundled Codex 0.170.0): a Codex agent ran `sleep 420` inside one silent tool call. The watchdog's probe at about 90 seconds logged `probeDeferred`, and at about 300 seconds the watchdog reattached and the command was killed, in 2 of 2 scripted runs. The same script finished in 2 of 2 runs on production build 73, which is `main` without this port. Source: the live check of pull request 376.
- Cause: Codex 0.170.0 starts threads with paginated history, which stores an item only when it completes. The probe's full page of the active turn omits a command that is still running, and the coordinator can't confirm it.
- Cause: `main` can't confirm the command either, because its full-history read omits it too. What saves the command on `main` is a side effect: Codex also sends a `deprecationNotice` when a client reads a paginated thread's full history, whether or not a turn is active, and the app counts that notification as progress. A probe whose notice the app handles in time restarts the watchdog's clock. The bounded read doesn't trigger the notice.
- Decision: when the probe's full page doesn't show a running command, the probe also reads `thread/backgroundTerminals/list` and adds each running command to the snapshot as an in-progress item. Codex reports the item ID that it sent in `item/started`, so the coordinator's existing match confirms the command. The request doesn't load history, and it exists in Codex 0.164.0, the oldest runtime with bounded reads. Source: the task decided that the watchdog must not end a running command because of this port, and that reads must not load full history. Using this request is the implementing agent's judgment.
- Decision: the fix is local. Upstream has the same probe at `694291949` and hasn't changed what it reads. Upstream commit `4f0ee21dd` only delays the reattach of a silent turn from 300 to 600 seconds. Source: upstream history from `d17409d48` to `694291949`.
- Evidence: a standalone Codex 0.170.0 app-server with an empty home and a fake local model ran the live check's script with `sleep 50`. While the command ran, the full page and the full-history read both listed only the user message, the full-history read also sent `deprecationNotice`, and `thread/backgroundTerminals/list` returned the command with the item ID from `item/started`. After it exited, that list was empty.
- Evidence: `testNativeToolProbeReportsRunningCommandThatFullPageOmits`, built from those payloads, fails with only the source change reverted and passes with it. `CodexBoundedThreadSnapshotTests` (16) and `CodexNativeSessionControllerInterruptTests` (2) pass, as do `make dev-lint` and `make conductor-selftest`.
- Evidence: a throwaway check, since deleted, ran the coordinator's watchdog recovery after 400 seconds without progress. With the fix, a running command restarts the watchdog's clock, and a command missing from Codex's list doesn't. Without the fix, neither does.
- Evidence: `Scripts/check_codex_app_server_schema.py` against the bundled Codex 0.170.0 prints "Checked: 47 methods, 208 parameter paths, 115 response paths".
- Not covered: `main`'s side effect protects every silent turn, and this fix protected only shell commands. Item 7 replaces it.

## 7. Watchdog reattached other silent turns

- Finding: item 6's fix left other silent turns exposed. Turns without a Codex event for more than five minutes are everyday use, such as a 10 to 20 minute `context_builder` call, an agent that waits for another agent, or a high-effort model response. Source: the coordinator's review of item 6.
- Evidence: a throwaway check, since deleted, ran the app's own watchdog loop at 100 times normal speed against `main` (`1ab0f1490`), item 6's fix (`e9f3669e4`), and this fix. A stub stood in for Codex. It answered every request with a simplified reply modeled on 0.170.0, including `deprecationNotice` for a full-history read, and sent nothing else for 620 simulated seconds. The two calls that the app tracks never reached a probe. The check stopped when the app replaced the session's controller, so it shows when recovery began, not how it ended:

  | Silent turn | `main` | Item 6's fix | This fix |
  |---|---|---|---|
  | Shell command still running | no reattach | no reattach | no reattach |
  | `context_builder` call that the app tracks | no reattach | no reattach | no reattach |
  | `agent_run` wait that the app tracks | no reattach | no reattach | no reattach |
  | RepoPrompt call that the app hasn't registered yet | no reattach | reattach at 303 s | no reattach |
  | Third-party MCP call | no reattach | reattach at 303 s | no reattach |
  | Model response without events | no reattach | reattach at 303 s | no reattach |
  | Control: model response without events, `legacy` history | reattach at 303 s | reattach at 301 s | reattach at 302 s |
  | Turn that ended, but whose completion event was lost | no recovery observed in 620 s | recovery began at 303 s | recovery began at 302 s |

- Decision: the port must not make the watchdog reattach a turn that `main` leaves alone, whatever the turn is waiting for. Source: the task.
- Decision: when a probe of a paginated thread succeeds and reports an active turn, the watchdog counts the answer as progress. `historyMode` in the `thread/read` response selects these threads, because Codex sends `deprecationNotice` only for them. Codex sends it for an idle thread too, and the check above saw no recovery of a lost completion on `main`. The branch counts only active turns, so recovery can start for an idle thread. Source: the task proposed counting the answer as progress; limiting it to paginated threads is the implementing agent's judgment, so that `legacy` threads keep the stall detection they have on `main`.
- Decision: the `thread/backgroundTerminals/list` request from item 6 is removed with its contract entry, because the watchdog no longer needs it. Source: the task.
- Decision: upstream commit `4f0ee21dd` isn't the fix. It lets a silent active turn wait 600 seconds instead of 300 and then reattaches it, which still ends a turn that `main` leaves alone. Source: the task.
- Limit: a turn that has really stalled while Codex still answers probes isn't detected on a paginated thread, on this branch or on `main`. The user can stop it by hand. On this branch, recovery can still start when Codex reports that the thread is idle. On both, it can start when Codex stops answering probes.
- Limit: a thread with `legacy` history is still reattached after 300 seconds of silence during a model response, on this branch and on `main`. Codex 0.170.0 starts a thread as paginated by default, but a client can choose `legacy`, so the mode doesn't show how old a chat is.
- Evidence: `testAnsweredProbeKeepsSilentActiveTurnOnPaginatedThread` covers the six silent turns and the `legacy` control. It fails for the shell command, the unregistered RepoPrompt call, the third-party call, and the model response with only the coordinator change reverted, and passes with it. The rest of `CodexBoundedThreadSnapshotTests` passes, as do `CodexNativeSessionControllerInterruptTests`, `CodexThreadBindingReadinessTests`, `CodexStartupSettlementTests`, `CodexMCPRoutingReadinessTests`, `CodexApprovalDecisionConstraintTests`, and `make dev-lint`.
- Evidence: `Scripts/check_codex_app_server_schema.py` against the bundled Codex 0.170.0 prints "Checked: 46 methods, 207 parameter paths, 113 response paths".

## 8. Watchdog discarded an active reply when the page failed

- Finding: item 7 covered only probes in which both requests succeed. After `thread/read` answered that the paginated thread was active, the probe still requested the turn's page. With a native tool open and a current authoritative turn ID, that's the full page. If the turn itself is larger than the 8,388,608-byte line limit, the page times out and the probe counts as failed. After repeated failures without progress past the 300-second threshold, the watchdog replaces the controller and ends the command. On `main`, the `deprecationNotice` arrives in its own small line before the oversized reply, and it counts as progress when the app handles it in time. Source: the independent review of `c810c091c..611631f13`, from the source and the measured size of the live check's 150 command outputs (9,830,400 bytes). Nobody has run this combination live.
- Decision: a watchdog probe returns as soon as `thread/read` answers that a paginated thread is active, and doesn't request the page. This covers the probe with a native tool open and the ordinary one. `readThreadSnapshot` keeps the page for its other callers. Repeated `thread/read` failures without progress can still start recovery after the 300-second threshold, and one failure only defers it. Source: the review and the task.
- Decision: the ordinary probe gets its own method, `readWatchdogProbeSnapshot`, because the follow-up queue, the Oracle provider, and the check after a reconnect also call `readThreadSnapshot` and need the page. Source: the implementing agent's judgment.
- Side effect: the page also let a probe close the transcript row of a command that had finished but whose completion event was lost. On a paginated thread, the command can now stay marked as running until the cleanup at the end of the turn, as on `main`. Evidence: the same accelerated check, with a finished command in an active turn, read the app's internal state after 620 simulated seconds. `main` still had the command marked as running in 20 of 20 sessions, and item 7's fix in none of 20. The check didn't run this fix, show the transcript row, or reach the end of a turn.
- Evidence: in `testAnsweredProbeKeepsSilentActiveTurnOnPaginatedThread`, a page requested after an active paginated reply would time out. The new assertion checks that no page is requested, and item 7's assertion checks that the controller is still in place after two probes. For `legacy` history and for an unanswered `thread/read`, the test checks that the controller is replaced, not how the run settles. With only the two source files reverted, both assertions fail for the shell command, the unregistered RepoPrompt call, the third-party call, and the model response. With the fix, 55 tests in the six affected Codex suites pass, as does `make dev-lint`.
- Not verified live: a debug build with this fix, including the scripted `sleep 420` after 150 large outputs in the same turn.

## 9. Small items from the two final reviews

- Finding: the watchdog counted a paginated thread's reply as progress even when the thread's status wasn't active but its page still listed a turn in progress. The controller skips the page only when the status is active, so the two disagreed, and the watchdog could wait without a limit. Nobody has seen Codex send that combination. Source: the second reviewer's reading of the code.
- Decision: the watchdog now also requires an active status before it counts the reply as progress. The mismatched reply goes on to the reattach decision, although `main` can keep waiting there because of the `deprecationNotice`. Source: the second review and the task.
- Decision: the reviewers' corrections to items 3, 6, 7, and 8 of this ledger are made in place. Source: both reviews.
- Evidence: `testAnsweredProbeKeepsSilentActiveTurnOnPaginatedThread` now also checks that an active paginated reply advances the watchdog's last progress time. New rows check that an idle paginated thread, with or without a stale turn in progress, gets its page and starts recovery. `testRichReadUsesOneBoundedMetadataPageAndLegacyKeepsExistingRead` now checks that an ordinary read of an active paginated thread still requests the page.
- Evidence: each new assertion fails without the source it protects. Without the progress record, the last-progress check fails for the four probed cases. Without the active-status check, the stale-turn row keeps its controller. When an idle paginated reply counts as progress, the idle row keeps its controller. When the watchdog skips the page for an idle thread, both idle rows fail the page check. When every read skips the page, the ordinary-read test fails.
- Evidence: with the change, 55 tests in the six affected Codex suites pass, as does `make dev-lint`, and no existing row changed its result.

## Run decisions

- Decision: base `main`, not stacked on #355 or #357. No symbol this port uses comes from either. #357 only activates the bounded paths for the bundled runtime by moving it to 0.164.0. Source: approved plan.
- Decision: items 1 and 2 run concurrently because they don't share a file. Item 3 follows item 2's commit because both edit the controller. Source: orchestrator judgment.
- Decision: each item's review loop and refactor review serve as the independent review and separate refactor pass that `CONTRIBUTING.md` step 4 asks for. Source: `CONTRIBUTING.md`.
- Decision: the run ledger is a separate `docs:` commit after the port commits. Source: orchestrator judgment, following earlier port ledgers.
