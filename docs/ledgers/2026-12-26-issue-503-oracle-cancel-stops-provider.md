# Stop the Oracle's provider on a deliberate cancel

When I cancelled an `oracle_send` or `ask_oracle` call, only the call ended. The `claude` process or Codex turn behind it wrote its answer to the end (#503).

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. A stopped Oracle call ends its provider | done | `fix(oracle): stop the provider when an Oracle call is cancelled on purpose` |
| 2. A delayed stop leaves a later call alone | done | `fix(oracle): keep each stop on the call I chose` |

## 1. A stopped Oracle call ends its provider

### Decisions

- **Two rules.** A deliberate cancel stops the provider. A call that only lost its client, through a timeout, a disconnect or a crash, lets the Oracle finish, and I find the answer in the chat. The fix covers one Oracle asked with `oracle_send` or `ask_oracle`. It adds nothing for groups of Oracles, and `context_builder` keeps its behavior.
- **A client's cancel notice counts as a lost client.** On 2026-12-26 I recorded what clients send to an MCP server that never answers. Codex CLI 0.180.0 sent the same text for its own timeout and for my interrupt. Claude Code 2.1.358 sent different texts, but another release can change them. The wrong guess in one direction loses an answer I paid for. In the other direction it costs provider time that's spent today anyway.
- **The action that asks for the stop marks the call.** Swift's task cancellation has no reason, and the function that cancels a run's calls is also used by the cleanup after a failed run and by the timer for an agent's next instruction. A mark set there would lose answers. These set the mark (`MCPToolCallStop`) right before they cancel: Cancel in the popover, the settings and on a tool card, Stop in Agent Mode, the cancel of `agent_run` and `agent_explore`, `agent_manage` `stop_session`, and a confirmed worktree change. A caller that someone adds later follows the lost-client rule until it sets the mark.
- **These don't set the mark:** a message with an image that restarts a waiting agent, Codex sign-out, deleting or rebinding an agent session, taking back a start, retiring an idle Claude Code process, and the teardown of agents when a tab or window closes, the workspace switches or the app quits. Nobody asked for the Oracle to stop there. Closing the tab, closing the window and switching workspaces still stop the chat itself.
- **A stopped call that hasn't sent its question doesn't send it.** Before, it still added the question and first stopped whatever the chat was answering. A call that lost its client still sends.
- **Late text is dropped.** A chunk that arrives after a stop could change the answer in memory after it was saved. Text, reasoning and token counts are now published only while the turn owns its chat, with the ownership check from #507.
- **A delayed `agent_run` cancel can't stop the next run.** The cancel checked a run, waited, and then cancelled whatever ran in the tab. With the mark, that could have ended the Oracle of a run that started in between. The cancel now captures the run it checked and does nothing when that run is no longer the active one. The reply reports the session's state at that moment. `stop_session` uses the same check, so no flag had to pass through the tab-wide cancel. I added this rule when I rechecked the design before building it.
- **The live checks run with model presets off.** With presets on, a call uses the first preset that fits its mode and ignores the configured Oracle model, so a check could test another provider than the one it names. I added this at the same time.

### Evidence

- Four tests in [MCPOracleCompletionPolicyTests](../../Tests/RepoPromptTests/MCP/MCPOracleCompletionPolicyTests.swift) call the real window tools with a provider stream that the test controls. I saw each one fail without the code it protects.
- `testUserStopEndsTheOracleTurnAndKeepsItsText`: the stop reaches the provider's stream, the saved chat keeps the question and the partial text, and a late chunk changes neither text nor tokens.
- `testLostClientLeavesTheTurnRunningAndSavesItsAnswer`: a cancelled request, a closed connection and the cleanup after a failed run each leave the answer to finish and be saved.
- `testStoppedCallThatHasNotSentLeavesTheChatAlone`: a call stopped before its chat is resolved leaves a newer turn alone, and a call stopped while it replaces an older turn doesn't add its question.
- `testDelayedAgentCancelLeavesTheNextRunsOracleRunning`: a cancel held until the next run has started leaves that run's Oracle running.
- The 17 suites that cover the changed files passed, 365 tests. After a last cleanup I ran the four closest suites again, and all 58 tests passed. Formatting, lint, the guardrails and the RepoPrompt build passed too.
- The tests show that the app asks the right stream to stop. They don't show that a process exits. I haven't run the debug app yet.

### Known limits

- Anthropic and OpenRouter keep reading their HTTP response after a stop (#533). The chat's turn ends, but the app can go on receiving the answer.
- The popover shows one call, so a later call from another client can hide Cancel for a waiting `oracle_send` (#506).
- A stop in the moment before a call is listed finds nothing to mark, and the Oracle finishes as before.

## 2. Keep a delayed stop on its original call

### Decisions from outside review

- I check the session and the attempt I confirmed before a worktree change stops a run. Each turn gets its own attempt ID, even when the app reuses a Claude process. A queued follow-up can start while Git prepares the worktree or while the app loads its roots.
- I cancel a pending start before waiting for request metadata. A replacement can start in the same tab during that wait. The app can also assign a fresh process ID to the same attempt when it starts an Agent Client Protocol (ACP) provider.
- The popover and Settings share one Cancel button. I cancel the displayed call during the click. `MCPServerViewModel` clears the call immediately, so I removed the temporary disabled state in both views.

### Evidence

I saw each regression before fixing it.

- `testConfirmedWorktreeChangeLeavesAFollowUpOnTheSameProcessRunning` switched worktrees and stopped the follow-up.
- `testAgentCancelDuringStartupStopsOnlyTheAcceptedStart` cancelled a replacement after a queued start or a gap between processes. It missed the intended ACP attempt when that attempt got a fresh process ID.
- `testCancelButtonStopsTheCallAtTheClickAndLeavesTheNextSlotAlone` gave a second call the slot immediately after the click. The queued action cancelled that second call.

I also changed `testDelayedAgentCancelLeavesTheNextRunsOracleRunning` to reuse one process across attempts and paused the stop during metadata lookup. When I removed the attempt check, the stop cancelled the follow-up.

With the check restored, all 177 tests passed in `AgentRunStartupTicketTests`, `AgentRunStartupSnapshotTests`, `ClaudeProviderStartedTurnTests` and `MCPOracleCompletionPolicyTests`. Swift formatting and lint passed.
