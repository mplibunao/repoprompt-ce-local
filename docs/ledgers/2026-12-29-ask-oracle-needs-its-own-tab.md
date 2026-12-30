# Run ledger: ask_oracle needs the agent's own tab

Request: none · Plan: none, one rule in one place

`ask_oracle` needs the agent's own tab.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The agent's own tab | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(oracle): ask_oracle needs the agent's own tab` |

## 1. The agent's own tab

- Decision: `ask_oracle` runs in the tab that its agent run is bound to, also while that tab is in the background. Without that tab, it refuses the call. Source: request.
- Decision: a call that names another tab or another window is refused too, so the agent learns that the question can't go there. It may name its own tab and window. Source: orchestrator judgment, and a review finding for the window.
- Decision: after a refusal, the agent's connection is back in the window of its run, so the next question is asked there. `agent_run` already uses the same function for its caller. Source: orchestrator judgment.
- Decision: if the refused call named a tab or window, the answer says that `ask_oracle` works only in the agent's own tab, that no question was asked, and to tell the user. If it named nothing, the answer is the general one that the other tools of an agent run give. A call that names an unknown tab is refused earlier, also with a general answer. The check runs before the step that applies the files the agent has just read, so that step can't refuse first with other advice. Source: request, and the review for the order.
- Decision: `oracle_chat_log` keeps its behavior. The helper through which it read a requested tab had no other user left and is gone, so it uses the one that `agent_run` uses. Source: orchestrator judgment.
- Evidence: 118 tests in `MCPOracleCompletionPolicyTests`, `MCPAskOracleWorktreeTests`, `MCPReadAutoSelectionRecoveryIntegrationTests` and `WindowRoutedFileToolIntegrationTests` pass, and the product builds. `testAskOracleUsesOnlyTheAgentsOwnTab` calls the real window tool with seven kinds of tab context: two are answered in the agent's own tab, and five are refused. `testAnAgentAsksOnlyInTheWindowOfItsRun` calls it through the dispatcher with two windows. Both tests fail without the change that they cover.
- Known limit: a window that a call of another tool names, or the window of a tab that it names, stays the connection's window for later calls. The next question is then refused once.
- Not checked yet: the debug app.
