# Run ledger: port upstream PR 1457, a resume timeout keeps the Codex conversation

Request: issue #415 · Plan: `port-1263-codex-lease-renewal-2026-12-25.md`

When Codex timed out twice in a row while opening a saved conversation, the app started an empty Codex thread that took the conversation's place. The run ports upstream PR 1457: a timeout fails the send with one error, keeps the conversation, and leaves the next send free to try it again.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. A timeout keeps the conversation and explains itself | done | pair (Claude Opus 5.5) | `fix(agent-mode): keep the Codex conversation when a resume times out`, `fix(agent-mode): keep a stale sign-in recovery off the run that replaced its own`, `test(agent-mode): name the timed-out request in the /compact reconnect test`, `fix(agent-mode): end a run whose reconnect to Codex times out` |
| 2. Live checks in the debug app | pending | | |

## Scope and differences from upstream

- Decision: port upstream PR 1457 instead of upstream PR 1263, which the run was first asked for. PR 1263 renews the MCP bootstrap lease (the admission of one RepoPrompt helper for one run) so that the replacement thread gets its tools. Upstream removed the replacement and the renewal with PR 1457, 18 days later. After this port, each send that follows a timeout takes its own run ID and lease, so there is nothing to renew. Source: approved plan, confirmed by the coordinating thread.
- Decision: the error opens with "Codex native resume failed" only when `thread/resume` or `thread/turns/list` timed out, and with "Codex startup failed" for a request sent before them. Upstream uses the first opening for every timeout. Reason: issue #415 asks that a failed resume is reported only when a resume was tried. Source: approved plan.
- Decision: from the second timeout in a row, the error says that Codex has timed out repeatedly and recommends Handoff to New Chat, or trying again later. Upstream's text gives the same advice in other words. It adds a sentence for agents, which a user would see in the chat, so the port leaves that out. "Try again" replaces upstream's "sending your message again", because `/compact` and `/goal` show the same text. Source: approved plan.
- Decision: a fresh thread that times out after a missing history file keeps the app's ordinary text, "Codex native start failed". Upstream adds that a new thread may exist, that the original conversation is kept, and that no message was sent. Reason: the short text is true, and that case isn't part of issue #415. Source: approved plan.
- Decision: a failed start returns its error to the caller, and the caller shows it. Upstream's start adds the error to the chat itself. A caller that drops the result therefore shows nothing, as two recoveries did until the outside review (see below). Source: approved plan.
- Decision: a start recognizes a timeout from the error of Codex or its controller, and only when no sign-in guidance replaced that error. Upstream checks the error that the guidance can replace. Source: design review finding.
- Decision: a request that the client names `<unknown>` is reported without a name. Upstream prints the name. Source: design review finding.
- Decision: when the sign-in recovery of a running turn finds no usable Codex process, it leaves an already settled failure alone, and it neither settles nor marks for reconnection a run that replaced its own. That is one of the four calls that issue #366 lists. Source: design review finding.
- Decision: leave out upstream's lane board, transcript diagnostic, startup disposition, and CI change. The code they serve doesn't exist here, or the typed startup failure already covers it. Source: approved plan.
- Decision: the branch is based on `main` at `c7702a858`, which contains pull request #502, the port of upstream PR 1659 that refuses messages during `/compact`. Both change `CodexAgentModeCoordinator.swift` and the same test files. Git merged them without a conflict, but the two together had the two problems under "Outside reviews". Source: coordinating thread.
- Known gap, the same as upstream: the request and its error text are cut at 120 characters. If the words that name the timeout come after the cut, a poll after a relaunch reports `agent_error` instead of `resume_timed_out`. The text of a real Codex request timeout is far shorter. Source: refactor review finding, declined.

## 1. A timeout keeps the conversation and explains itself

- Decision: `CodexFreshStartFallbackFailure` marks an error of the fresh thread that the app starts when Codex says the history file is missing, as in upstream. That start sends its setup requests again, so the name of the failed request can't show which of the two attempts failed. Source: design review finding.
- Decision: `FailureReason.classify` reads `resume_timed_out` from the error's text at the same place as upstream, after the words for a cancellation. An earlier version checked it first. Reason: match upstream, and no known error text contains both. Source: orchestrator judgment.
- Decision: keep the two helpers that count timeouts apart. A review suggested merging them. They predate the port, and upstream keeps both. Source: orchestrator judgment.
- Evidence: `testRepeatedResumeTimeoutsKeepTheSavedThreadAndTheNextSendResumesIt` failed on the old code in both of its cases, a timeout of `thread/resume` and one of `skills/extraRoots/set`. The second send made a third controller that targeted no thread.
- Evidence: with the wrapper and the sign-in change taken out, `testFailedFreshStartAfterAMissingRolloutIsNotAResumeFailure` failed in its three cases, and `testManagedAuthRecoveryReportsATimedOutReconnect` reported the sign-in text and `agent_error`.
- Evidence: these suites pass: `CodexMCPRoutingReadinessTests` (14 tests), `CodexThreadBindingReadinessTests` (16), `CodexStartupSettlementTests` (11), `AgentRunStartupSnapshotTests` (22), and `AgentRunMCPToolServiceSteerResumeTests` (17). The `RepoPrompt` and `repoprompt-mcp` builds, format, lint, and guardrails pass too.
- Evidence: the correctness review and the refactor review ended with no open finding inside the port.

An independent review (GPT-6.3 Astra) compared the branch with upstream PR 1457 and upstream `main`. It found no path that still replaces the saved thread after a timeout. Its findings:

- Should-fix, fixed: a stale sign-in recovery could still mark the run that replaced its own for reconnection, because only the later settlement checked the owner. The recovery now checks the owner first.
- Should-fix, fixed: no test covered a timed-out process whose helper had already connected. The main test now confirms the first send's route before its timeout, checks that the third send still waits for its own, and checks that both timed-out controllers were shut down. With the shutdown taken out, only that check failed.
- Nit, declined: no test covers the two checks in the sign-in recovery. Issue #366 covers that race on all four calls and asks for the test.
- Nit, fixed: this ledger misdescribed upstream's text for repeated timeouts.

- Deferred: #485, a sign-in refresh during a start can fail that one send.
- Deferred: #366, a sign-in recovery can settle a run that replaced its own. Three of its four calls are unchanged.

### Outside reviews

Two reviewers read the branch at `47fe99127`. Gemini 4 Neon had no findings. GPT-6.3 Astra had two, both about how the port meets #502:

- Blocker, fixed: the combined test target didn't compile. A test from #502 still used the scripted start that this port renamed. Neither branch showed it alone, and the merge check only looked for conflicts.
- Should-fix, fixed: a reconnect that timed out could leave a running `/compact` in a chat that refuses every message. When Codex's process ends, the recovery reconnects and asks to keep the run ID, but the start under the lease didn't pass that on. The timeout then removed the run ID, and the recovery dropped the result as stale. This gap is #484. It predates the port, and #502 made it worse, because the chat then refused every message as well.
- Decision: the start under the lease passes the caller's choice on. Ordinary sends still take a new run ID, and the check for stale results is unchanged. Source: outside review finding.
- Evidence: `testTimedOutReconnectDuringACompactionEndsTheRun` ends the scripted Codex's event stream during a compaction, with a real lease. Without the fix, the run published no result and showed no error, and the next message was refused. With it, the run ends once as failed with `resume_timed_out`, and the next message resumes the saved thread under a new run ID.
- Evidence: a throwaway test measured both recoveries of #484 during an ordinary turn, one started by the stall watchdog in its own task and one by the end of the event stream. Without the fix, both runs stayed `running` on "Reconnecting…" without an error or a run ID. With it, both ended once as failed with `resume_timed_out`, and the next message resumed the saved thread. The committed test covers the event stream, not the watchdog.
- Decision: a restart that times out while a question or approval waits also keeps its run ID now, so a chat that waits for an approval can still be stopped. Before, it lost the ID. This comes from reading the code. Source: orchestrator judgment.
- Evidence: these suites pass on the new base: `CodexMCPRoutingReadinessTests` (15 tests), `CodexThreadBindingReadinessTests` (16), `CodexStartupSettlementTests` (11), `AgentRunStartupSnapshotTests` (46), and `AgentRunMCPToolServiceSteerResumeTests` (20).
