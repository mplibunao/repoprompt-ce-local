# Context Builder asks every Oracle

I ported the Context Builder changes from upstream PR 884 and its follow-ups so I can get separate answers from several models in one run.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Prepare the prompt | done | `feat(context-builder): prepare one prompt for several Oracles` |
| 2. Run and stop the Oracles | done | `feat(context-builder): run and settle each Oracle separately` |
| 3. Deliver the answers through MCP | done | `feat(mcp): return every Context Builder answer and export large replies` |
| 4. Show the result on the card | done | `feat(agent-mode): show how many Oracles answered Context Builder` |
| 5. Switch workspaces during a follow-up | done | `test(context-builder): check workspace switches before and during a send` |
| 6. Ask the primary in an inactive workspace | done | `test(context-builder): exercise follow-ups in an inactive workspace` |
| 7. Show the limit on additional Oracles | done | `fix(context-builder): show the limit on additional Oracles` |
| 8. Switch while saving the answers | done | `fix(context-builder): return finished answers after a workspace switch` |

## 1. Prepare the prompt

I used the instructions from upstream PR 884 for plans and reviews with several Oracles. I ask each model to cite the evidence for a plan and to check the evidence independently for a review. I leave the prompt unchanged for questions and for all requests to one Oracle.

All 12 tests in `ContextBuilderFollowUpFinalizationMonitorTests` passed. I checked the bytes in the final user entry for each mode with one Oracle, including prompts that already had `<user_instructions>` tags. For three Oracles I checked the exact text and paragraph order before packaging.

## 2. Run and stop the Oracles

I take the primary and all additional models from the same profile. The window captures it when generation starts. An MCP call captures it before discovery, even when no primary is configured. With a Model Preset I still ask one model. For a workspace outside the window I validate only the primary and keep the existing headless path. I mark the reply so the MCP tool can explain when I reduced a group to one.

I build one message, then monitor each answer separately. Until every Oracle finishes, I show the primary’s progress. If the primary fails, I show the first complete answer in roster order and label it with the model. I keep the primary chat ID for continuations. When a client stops a call, times out or disconnects, I cancel only that call’s queries. An individual Oracle timeout leaves the others running.

I used the code at `4039458b4` as the starting point. #451 had already replaced `newChatAIModel` with the profile captured in `ContextBuilderAgentViewModel.swift` at line 4980 and read at 5909. In that file I found `cancelBackgroundPlanGeneration` stopping the chat at 5070, `promptText` at 5485, `sendMessage` at 5548 and cancellation by query at 5608. The prepared message check was at `OracleViewModel.swift:3283–3301`. I reused the choice between one model and a group that `selectModel` already returned. The follow-up helper had called `singleModel()`, which rejects groups.

I also checked for an active query or unsaved messages before reusing an empty chat. Without that check the Review retry missed the transport and didn’t return an answer. I kept this rule local to Context Builder. I left ordinary Oracle sends alone because they have different rules for continuing a chat.

All 19 tests in `ContextBuilderFollowUpFinalizationMonitorTests` and 51 in `MCPOracleCompletionPolicyTests` passed. I checked the packaged messages and saved questions for three Oracles in all three modes, an unavailable or failed primary, silent and partial timeouts, and cancellation during a later turn. The inactive workspace test covered model selection. The window switch and actual provider shutdown still need a live check.

## 3. Deliver the answers through MCP

I keep the primary chat ID in the continuation hint, even when only the other Oracles answered. For a group I name the number of Oracles and the tool that continues the conversation. I add the note about an inactive workspace only when that restriction left the primary to answer alone.

I measure the whole formatted reply against the limit of 20,000 estimated tokens. Above it, I write one file to the destination I captured before discovery and send the path first. An explicit `false` prevents the export. If writing fails, I return every answer unless the call was cancelled or lost its tab. A request to export one Oracle’s answer still reports a write error.

At `4039458b4`, `MCPContextBuilderDescriptions.workflow` was at `MCPDomainCanonicalToolDefinitions.swift:1485`. I changed the canonical schema as well as the tool registration because the canonical definition supplies the text in `tools/list`. The export instruction already took the lane count at `MCPContextBuilderToolProvider.swift:952`. I reused the formatter in `ToolOutputFormatter.swift`. The limit on reading back one chat message was at `OracleViewModel+MCP.swift:1394`.

All 25 tests in `OracleGroupReplyTests`, `DirectHeadlessCompositionTests` and `MCPDomainStandaloneCompositionTests` passed. I checked the failed primary, both continuation hints, the export options and cancellation during a write. I regenerated the schema, checked it again without the update marker and verified the catalog fingerprint. Only the `context_builder` entry changed.

## 4. Show the result on the card

When I ask several Oracles, I show the number of answers on the completed card. I open the first complete answer in that call’s roster, or the primary if nobody answered. For a fresh result I read the lane statuses, including those in an exported reply. For a saved result I use the count and chat ID saved with the call. The card opens the same chat even after a later turn.

At `4039458b4`, `ContextBuilderToolCards.swift:195` already used the group status from #550. I found `contextBuilderFollowUpChatID` at line 568. I also read grouped results inside `rawOutput`, so the card can find the counts and chat ID inside that wrapper. The Settings view had no sentence about asking only the first Oracle, so I left it alone.

All 24 tests in `OracleGroupReplyTests` and `OracleOperationToolCardRoutingTests` passed. I checked the count, status and chat ID for two turns of one group before and after saving each result. I also checked the case where nobody answered. I still need to check how the card looks and which chat it opens after restarting the app.

## 5. Switch workspaces during a follow-up

I checked what the MCP caller gets when I switch workspaces after model selection. At `4039458b4`, one Oracle returned an answer if I switched before the send. At `89b58acd1`, that switch cancels the follow-up before it creates a chat or sends a message. I kept the workspace check for both one and three Oracles.

When I confirmed a switch while an answer was streaming, the caller got `CancellationError` on both revisions. The group at `89b58acd1` behaved the same way. I kept the existing cancellation checks.

In `ContextBuilderFollowUpFinalizationMonitorTests`, the packaging test caught a send for one Oracle and three sends for the group when I temporarily removed the workspace check. The streaming test failed for both rosters when I replaced cancellation with a `missingWorkspace` error.

On the first rerun `testReviewRefusesMissingOracleAndUsesWorkspaceChoiceAtRetryLaunch` lost a chat between two reads of the session list. The next run passed without a change. I now wait for workspace restoration before I set up the saved review. All 21 tests passed with the original app code and the updated fixture.

## 6. Ask the primary in an inactive workspace

I changed `testInactiveWorkspaceReducesOnlyAGroupToItsPrimary` to start a follow-up for a tab in the first workspace while the window shows a second workspace with the same root. I used the tab’s original workspace ID and replaced the provider transport so I could count sends and check the model. Only the primary answered for a group. The reply explained why. I got one answer and no note with one Oracle or a compatible Model Preset.

I removed `reply.reducedToPrimaryForInactiveWorkspace = reduced` from `runMCPPlanOrQuestion` and reran the test. The group failed both checks. The flag was false and the continuation hint lost the workspace note. I restored the line and all 21 tests passed. I exercised the follow-up and hint in the test. The live workspace switch cancelled discovery before I could check this reply.

## 7. Show the limit on additional Oracles

With five additional Oracles, the window showed “Unknown error” and a description of the Swift error. I now use the message from `ChatToolError`. In `testReviewRefusesMissingOracleAndUsesWorkspaceChoiceAtRetryLaunch` I checked that the window shows the limit and doesn’t send the request. The new check failed before the fix. All 21 tests passed with it.

I checked how `uiFollowUpSelection` and `selectModel` handle a blank primary. Without a Model Preset, both the window and MCP refuse that follow-up even when other Oracles are configured. An unavailable primary with a configured model ID can fail its own lane while the others answer.

## 8. Switch while saving the answers

I switched workspaces directly after all three Oracles finished, while the first chat was saving its result. I used the same tab ID in both workspaces. I added `testMCPSwitchDuringGroupSettlementReturnsEveryAnswerAndUpdatesOnlyTheOriginalTab` to `76b9db885` and ran it before changing the app. It threw `CancellationError()`.

I still check the workspace before I create a chat or send a question. After the group finishes I check cancellation and whether the same follow-up is still running. I record the active chat in the original workspace.

The test now returns all three answers. I got three `result_not_saved` warnings, one for each Oracle. The destination tab has no active chat. All 22 tests in `ContextBuilderFollowUpFinalizationMonitorTests` and 51 in `MCPOracleCompletionPolicyTests` passed.
