# Run ledger: stop any answer from the Oracle popover

Request: #534 · Plan: none, one condition

The popover had Stop only for a group of Oracles, and only for the agent's current run. Now every answer in the standard popover has Stop while it's coming in, unless the chat belongs to an agent session other than the tab's.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Stop | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(agent-mode): stop any answer from the Oracle popover` |

## 1. Stop

- Decision: a chat with one Oracle gets the same Stop as a group. Source: request.
- Decision: Stop works for every run of the same agent session, not only the current one. The run that asked can be over while its Oracle still answers. This replaces the rule in [the ledger of the Oracle lanes](2026-12-27-oracle-pill-lanes.md), section 4. Source: request.
- Decision: a chat without an agent session has Stop, whichever agent its tab has. An MCP client can ask and disconnect. After that, only closing the tab or window, or switching the workspace, would stop the answer. Source: orchestrator judgment.
- Decision: another agent's answer has no Stop, and neither has the read-only view of a Context Builder answer. If a tab has lost its agent, a chat of that agent has no Stop either. I found no sure way to get there while an answer is coming in, so the condition stays simple. Source: request, and orchestrator judgment for the lost agent.
- Decision: a Context Builder answer that I open from the pill has Stop too. With one Oracle, Stop ends the whole call as cancelled, the same as Cancel in Context Builder. Source: review finding.
- Evidence: all 31 tests of the Oracle pill pass. With the group condition back, the test of Stop fails for one Oracle. With the current run required, it fails for a later run. Without the exception for a chat without an owner, it fails for that chat. Lint, guardrails and the `RepoPrompt` build pass.
- Not checked yet: the debug app.
