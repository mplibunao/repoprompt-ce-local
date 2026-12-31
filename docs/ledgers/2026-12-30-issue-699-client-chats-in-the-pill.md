# Run ledger: an MCP client's running answer in the agent's Oracle pill

Request: #699 · Plan: kept locally, accepted before the work started

In a tab whose agent had Oracle chats, the Oracle pill didn't show a question that an MCP client had asked there. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The pill's chats | done | pair · Orchestrate 1/1 (#699): a client's running answer in the pill | `fix(oracle): show an MCP client's running answer in the agent's pill` |

## 1. The pill's chats

- Decision: a chat without an owner joins the agent's chats while it's answering. That is a chat of an MCP client, the user's own question, or a Context Builder answer that the user started. When the answer ends, the earlier rule holds again. Source: request and approved plan.
- Decision: a popover that shows such a chat keeps it after the answer has ended, also when the agent's run changes. A run can end without an action of the user, and the popover then jumped to the agent's chat. Source: review finding.
- Decision: a group joins with all of its chats, because the menu lists a group under its first chat, which can finish before the others. Source: approved plan.
- Decision: owners, Stop and the read-only route don't change. Source: approved plan.
- Decision: a click on the agent's running `ask_oracle` card opens the agent's newest running chat. A chat without an owner opens there only if the agent has no chat. The pill itself opens the newest of all running chats. Source: review finding.
- Decision: the rule for chats without an owner stands in one place, after the choice of the agent's own chats, and one check says whether a chat has an owner. Which chats the pill offers, which one the card opens, and whether a shown chat stays are still three functions, because their rules differ. Source: refactor analysis.
- Decision: the route that the card uses keeps its name. It says what the card asks for, and the pill decides which chat answers. Source: refactor analysis.
- Evidence: two new tests cover the rule, the card's choice and the menu with Stop. `testCompletedOracleHistorySurvivesRunAdvanceWithinSameAgentSession` now also covers the popover that keeps its chat. Eight parts of the change were switched off one at a time, and at least one test fails without each. 179 tests in the four suites that use the pill, its card and the Oracle's tools pass, and the product builds.
- Evidence: before this run, all 405 tests in 16 suites passed on build 90, together with the other five Oracle fixes of this stack.
- Review: two Oracles reviewed the change twice, and the second time they had no findings. After the refactoring, both confirmed that behavior was unchanged.
- Evidence: in the debug app, nine steps passed, and with both answers running, a click on the card opened the agent's chat and the pill opened the client's.
- Not checked yet: in the debug app, a popover that shows a client's finished answer while the agent's run ends.
