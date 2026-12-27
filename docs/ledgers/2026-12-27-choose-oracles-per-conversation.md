# Choose Oracles for a new conversation

I ported the choice of additional Oracles from upstream PR 1587. For a group, I save the selected models in its existing membership so follow-ups reach the same models.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Choose additional Oracles on a new send | done | `feat(oracle): choose additional models for a new conversation` |
| 2. Choose before Context Builder starts discovery | pending | |

## 1. Select the models for a new conversation

I filter the configured list by ID to keep its order and any duplicate entries. I include the count for each ID in the error because Agent Mode can’t call `oracle_utils`. I reject a choice on an explicit follow-up before it can switch the connection to another tab. I check for an implicit follow-up once I know which chat would receive it.

I saw both send tools reject the new argument before the change. I also reproduced a rejected call switching tabs and a blank primary showing the window’s model. After the fixes, all 87 tests in the Oracle and two schema suites passed.
