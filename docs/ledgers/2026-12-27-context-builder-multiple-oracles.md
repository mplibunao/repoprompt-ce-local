# Context Builder asks every Oracle

I ported the Context Builder changes from upstream PR 884 and its follow-ups so I can get separate answers from several models in one run.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Prepare the prompt | done | `feat(context-builder): prepare one prompt for several Oracles` |
| 2. Run and stop the Oracles | done | `feat(context-builder): run and settle each Oracle separately` |
| 3. Deliver the answers through MCP | pending | |
| 4. Show the result on the card | pending | |

## 1. Prepare the prompt

I used the instructions from upstream PR 884 for plans and reviews with several Oracles. I ask each model to cite the evidence for a plan and to check the evidence independently for a review. I leave the prompt unchanged for questions and for all requests to one Oracle.

All 12 tests in `ContextBuilderFollowUpFinalizationMonitorTests` passed. I checked the bytes in the final user entry for each mode with one Oracle, including prompts that already had `<user_instructions>` tags. For three Oracles I checked the exact text and paragraph order before packaging.

## 2. Run and stop the Oracles

I take the primary and all additional models from the same profile. The window captures it when generation starts. An MCP call captures it before discovery, even when no primary is configured. With a Model Preset I still ask one model. For a workspace outside the window I validate only the primary and keep the existing headless path. I mark the reply so the MCP tool can explain when I reduced a group to one.

I build one message, then monitor each answer separately. Until every Oracle finishes, I show the primary’s progress. If the primary fails, I show the first complete answer in roster order and label it with the model. I keep the primary chat ID for continuations. When a client stops a call, times out or disconnects, I cancel only that call’s queries. An individual Oracle timeout leaves the others running.

I used the code at `4039458b4` as the starting point. #451 had already replaced `newChatAIModel` with the profile captured in `ContextBuilderAgentViewModel.swift` at line 4980 and read at 5909. In that file I found `cancelBackgroundPlanGeneration` stopping the chat at 5070, `promptText` at 5485, `sendMessage` at 5548 and cancellation by query at 5608. The prepared message check was at `OracleViewModel.swift:3283–3301`. I reused the choice between one model and a group that `selectModel` already returned. The follow-up helper had called `singleModel()`, which rejects groups.

I also checked for an active query or unsaved messages before reusing an empty chat. Without that check the Review retry missed the transport and didn’t return an answer. I kept this rule local to Context Builder. I left ordinary Oracle sends alone because they have different rules for continuing a chat.

All 19 tests in `ContextBuilderFollowUpFinalizationMonitorTests` and 51 in `MCPOracleCompletionPolicyTests` passed. I checked the packaged messages and saved questions for three Oracles in all three modes, an unavailable or failed primary, silent and partial timeouts, and cancellation during a later turn. The inactive workspace test covered model selection. The window switch and actual provider shutdown still need a live check.
