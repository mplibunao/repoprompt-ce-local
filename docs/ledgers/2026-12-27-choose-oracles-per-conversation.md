# Choose Oracles for a new conversation

I ported the choice of additional Oracles from upstream PR 1587. For a group, I save the selected models in its existing membership so follow-ups reach the same models.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Choose additional Oracles on a new send | done | `feat(oracle): choose additional models for a new conversation` |
| 2. Choose before Context Builder starts discovery | done | `feat(context-builder): choose additional Oracles before discovery` |

## 1. Select the models for a new conversation

I filter the configured list by ID to keep its order and any duplicate entries. I include the count for each ID in the error because Agent Mode can’t call `oracle_utils`. I reject a choice on an explicit follow-up before it can switch the connection to another tab. I check for an implicit follow-up once I know which chat would receive it.

I saw both send tools reject the new argument before the change. I also reproduced a rejected call switching tabs and a blank primary showing the window’s model. After the fixes, all 87 tests in the Oracle and two schema suites passed.

## 2. Choose before Context Builder starts discovery

I extended the choice to Context Builder so I can limit a plan, question or review to the models I need. I reproduced two races during review. I now resolve explicit choices before provider validation. Changing the profile or enabling a preset during validation leaves those choices intact. I reject a chosen group if the workspace becomes inactive before discovery or sending. When I omit the argument, the existing primary-only fallback still applies.

I saw the old code start discovery for invalid requests. With `additional_oracles: []`, the wrapped test message went from 392 bytes to 68 and reached only the primary. The standalone headless server now rejects the argument on all three tools before checking provider inputs. All 59 focused tests passed.
