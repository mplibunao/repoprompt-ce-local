# Run ledger: give each Codex run its own result

Request: [#737](https://github.com/mplibunao/repoprompt-ce-local/issues/737) and [#697](https://github.com/mplibunao/repoprompt-ce-local/issues/697) · Plan: `codex-unanswered-start-and-joined-process-exit-2026-12-31.md`

An agent that waits for a message Codex never answered gets that message's own result. A run whose Codex process exits while the chat prepares another command fails within seconds and returns an unsent follow-up once.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The watchdog decides an unanswered start (#737) | done | pair · Orchestrate 1/2: #737 unanswered start belongs to its watchdog | `fix(codex): give a message that Codex never answers its own result` |
| 2. A process exit during preparation ends the run (#697) | pending | | |

## The base of the plan

- Decision: the plan was written on build 90 (`5240655f0`) and the run started on build 91 (`e0868117b`). Before the first commit the branch moved to build 92 (`bac1fc876`). Source: request.
- Evidence: `CodexAgentModeCoordinator.swift`, the native controller and client, `AgentTabSession.swift`, the terminal barrier and the Codex test files are identical in the three builds. In `AgentModeViewModel.swift` the code that the plan names moved by a few lines. The plan's coordinator line numbers also count an earlier trial patch that this run used only as input.

## 1. The watchdog decides an unanswered start (#737)

- Decision: when the stall watchdog replaces the connection, the send that still waits takes the watchdog's decision. It gave the run up before, and the watchdog then failed its own ownership check. Source: approved plan.
- Decision: an idle thread settles the run only with the run's own named turn on the same thread. An earlier turn's result fails the run with "Repo Prompt could not verify whether the Codex run is still active. Reconnect required." Only a compaction that Codex never reported still has nothing to compare. Source: approved plan.
- Decision: a live turn on the new connection keeps the run only if it is named, is the only candidate and belongs to the same thread. Accepted messages keep the old tolerance for an unnamed running turn. Source: approved plan.
- Decision: the run's own finished turn comes before another turn that still runs, and a turn that only the thread names counts only while the thread is active. An idle thread can list a turn that never finished. Source: implementing agent, from step 3 of the plan.
- Decision: the watchdog refuses a resume that returns another thread before anything is saved from it. Source: approved plan.
- Decision: while the watchdog looks for the turn, no other turn can become the run's turn, because its completion would end the run. Source: review finding.
- Decision: the coordinator ends a run that a cancelled watchdog left undecided. The runner can't, because its own commit expects the provider buffers to be drained. Source: implementing agent.
- Decision: Stop ends the wait for the old process and for the reconnect's sign-in refresh, so the next message is accepted at once. It still goes out only after the old process has exited. Source: approved plan for the process, review finding for the refresh.
- Decision: the watchdog leaves a connection alone while its sign-in is refreshed, because a login can take longer than the stall threshold. Source: implementing agent.
- Decision: the routing fixture keeps its folder by value, because a chat save that outlives its test crashed the whole suite. The late save came from a hook in a new test, which now lets go of its fixture. Source: a crashed run, orchestrator judgment.
- Evidence, on build 92 after the refactor: 175 tests in five suites, 0 failures (`AgentRunStartupSnapshotTests` 87, `CodexBoundedThreadSnapshotTests` 17, `CodexMCPRoutingReadinessTests` 34, `CodexStartupSettlementTests` 14, `CodexThreadBindingReadinessTests` 23). Lint and the product build pass. On `main`'s coordinator all nine new tests fail: an earlier success ends the run as completed, also in the result that a waiting agent reads, the send ends before the watchdog has decided, and the run stays open.
- Evidence: each protection was switched off on its own, 29 in all, and each one failed the test that covers it. After the refactor the seven at the turn decision failed again, and so did a new one for a known turn on a page without the older turns.
- Decision: the refactor pass moved the choice of the turn into `CodexRecoveringTurn.match` and shared the setup of the new tests. It left the change near its size, 388 added and 109 removed lines in the coordinator where the plan expected 110 to 160 added. The plan hadn't counted the rules for a turn that still runs on the new connection, the filter for other turns' events, or a Stop during each of the waits. Each has a test. Source: refactor review.
- Deferral: one helper for the registration of a start and its request, which both the send and the sign-in resend write out. It would save one line at best.
- Deferral: after a sign-in failure that an event reported for an unanswered message, a failed refresh ends the run, but the send keeps waiting until Stop or until the connection closes. Build 91 does the same. Since the watchdog now leaves a refreshing connection alone, it also happens when the refresh takes longer than the stall threshold.
- Deferral: if Codex reports a whole turn but never answers the request that started it, the run ends, but the send keeps waiting until the connection closes, as before.
- Deferral: after Stop while a new Codex process is still starting, the next message is turned away until that process is cleaned up, as before.
- Deferral: the completion of a turn without an ID ends the run of an accepted message, whichever turn it was, as before.
- The deferrals about runs and sends are faults that `main` already had. None has an issue yet.
- Not covered by a test: a start that someone cancels while its run goes on, and the recheck after the turn is installed.
- Not checked yet: the debug app, with the stand-in that leaves one message unanswered.
