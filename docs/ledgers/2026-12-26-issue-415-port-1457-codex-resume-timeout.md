# Run ledger: port upstream PR 1457, a resume timeout keeps the Codex conversation

Request: issue #415 · Plan: `port-1263-codex-lease-renewal-2026-12-25.md`

When Codex timed out twice in a row while opening a saved conversation, the app started an empty Codex thread that took the conversation's place. The run ports upstream PR 1457: a timeout fails the send with one error, keeps the conversation, and leaves the next send free to try it again.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. A timeout keeps the conversation and explains itself | done | pair (Claude Opus 5.5) | `fix(agent-mode): keep the Codex conversation when a resume times out` |
| 2. Live checks in the debug app | pending | | |

## Scope and differences from upstream

- Decision: port upstream PR 1457 instead of upstream PR 1263, which the run was first asked for. PR 1263 renews the MCP bootstrap lease (the admission of one RepoPrompt helper for one run) so that the replacement thread gets its tools. Upstream removed the replacement and the renewal with PR 1457, 18 days later. After this port, each send that follows a timeout takes its own run ID and lease, so there is nothing to renew. Source: approved plan, confirmed by the coordinating thread.
- Decision: the error opens with "Codex native resume failed" only when `thread/resume` or `thread/turns/list` timed out, and with "Codex startup failed" for a request sent before them. Upstream uses the first opening for every timeout. Reason: issue #415 asks that a failed resume is reported only when a resume was tried. Source: approved plan.
- Decision: the text for repeated timeouts gives no count and doesn't blame the conversation, as upstream's does. "Try again" replaces upstream's "sending your message again", because `/compact` and `/goal` show the same text. Source: approved plan.
- Decision: a start recognizes a timeout from the error of Codex or its controller, and only when no sign-in guidance replaced that error. Upstream checks the error that the guidance can replace. Source: design review finding.
- Decision: a request that the client names `<unknown>` is reported without a name. Upstream prints the name. Source: design review finding.
- Decision: when the sign-in recovery of a running turn finds no usable Codex process, it leaves an already settled failure alone and settles only the run it started for. That is one of the four calls that issue #366 lists. Source: design review finding.
- Decision: leave out upstream's lane board, transcript diagnostic, startup disposition, CI change, and its sentence for agents in the error. The code they serve doesn't exist here, or the typed startup failure already covers it. Source: approved plan.
- Known gap, the same as upstream: the request and its error text are cut at 120 characters. If the words that name the timeout come after the cut, a poll after a relaunch reports `agent_error` instead of `resume_timed_out`. The text of a real Codex request timeout is far shorter. Source: refactor review finding, declined.

## 1. A timeout keeps the conversation and explains itself

- Decision: `CodexFreshStartFallbackFailure` marks an error of the fresh thread that the app starts when Codex says the history file is missing, as in upstream. That start sends its setup requests again, so the name of the failed request can't show which of the two attempts failed. Source: design review finding.
- Decision: `FailureReason.classify` reads `resume_timed_out` from the error's text at the same place as upstream, after the words for a cancellation. An earlier version checked it first. Reason: match upstream, and no known error text contains both. Source: orchestrator judgment.
- Decision: keep the two helpers that count timeouts apart. A review suggested merging them. They predate the port, and upstream keeps both. Source: orchestrator judgment.
- Evidence: `testRepeatedResumeTimeoutsKeepTheSavedThreadAndTheNextSendResumesIt` failed on the old code in both of its cases, a timeout of `thread/resume` and one of `skills/extraRoots/set`. The second send made a third controller that targeted no thread.
- Evidence: with the wrapper and the sign-in change taken out, `testFailedFreshStartAfterAMissingRolloutIsNotAResumeFailure` failed in its three cases, and `testManagedAuthRecoveryReportsATimedOutReconnect` reported the sign-in text and `agent_error`.
- Evidence: these suites pass: `CodexMCPRoutingReadinessTests` (14 tests), `CodexThreadBindingReadinessTests` (16), `CodexStartupSettlementTests` (11), `AgentRunStartupSnapshotTests` (22), and `AgentRunMCPToolServiceSteerResumeTests` (17). The `RepoPrompt` and `repoprompt-mcp` builds, format, lint, and guardrails pass too.
- Evidence: the correctness review and the refactor review ended with no open finding inside the port.
- Deferred: #484, a stall or connection-loss recovery whose resume times out leaves its run `running` without an error.
- Deferred: #485, a sign-in refresh during a start can fail that one send.
- Deferred: #366, a sign-in recovery can settle a run that replaced its own. Three of its four calls are unchanged.
