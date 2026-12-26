# Context Builder asks every Oracle

I ported the Context Builder changes from upstream PR 884 and its follow-ups so I can get separate answers from several models in one run.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Prepare the prompt | done | `feat(context-builder): prepare one prompt for several Oracles` |
| 2. Run and stop the Oracles | pending | |
| 3. Deliver the answers through MCP | pending | |
| 4. Show the result on the card | pending | |

## 1. Prepare the prompt

I used the instructions from upstream PR 884 for plans and reviews with several Oracles. I ask each model to cite the evidence for a plan and to check the evidence independently for a review. I leave the prompt unchanged for questions and for all requests to one Oracle.

All 12 tests in `ContextBuilderFollowUpFinalizationMonitorTests` passed. I checked the bytes in the final user entry for each mode with one Oracle, including prompts that already had `<user_instructions>` tags. For three Oracles I checked the exact text and paragraph order before packaging.
