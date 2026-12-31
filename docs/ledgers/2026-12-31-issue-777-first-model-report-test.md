# Run ledger: a test of the first model report that doesn't depend on a background task

Request: #777 · Plan: local, the task text for the failed test

A test from #420 failed once on GitHub's runner and passed on my Mac. The run had to find out whether the test or the app was at fault, and to fix the test if it was the test.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Check the open chat without waiting for a background task | done | pair · Orchestrate 1/1 (#777): a test that doesn't depend on a background task | `test(models): check the open chat right after the first model report` |

## 1. Check the open chat without waiting for a background task

An agent wrote the commit before this run. The run reviewed it with RepoPrompt's Context Builder.

- Finding: the test was at fault. It set the file count of an idle chat by hand, sent the first model report, and checked the count only after it had waited for the Oracle model list. In that time, the chat's Auto Edit state could arrive from a background task. That refreshes the whole chat and replaces the count with the one from the last tool result. In the app, a full refresh reads the tab's stored selection and gets the right count. The test's chat has no tab. Source: plan.
- Decision: the test checks the open chat right after the store has accepted the report, and waits for the model list afterwards. The store calls its subscribers before `accept` returns. No source file of the app changed. Source: plan.
- Evidence: on build 90 (`5240655f0`), with the model list held back for 3.5 seconds, the old test failed with 1 file and 10 tokens, as on the runner. The new one passed. With the report's refresh replaced by a full refresh of the chat, the new test failed with the same numbers. It still catches the fault it was written for.
- Evidence: all 23 tests of `ClaudeDiscoveredModelTests` passed on build 90 with this commit, and formatting and lint are clean.
- Evidence: the review took one round with two reviewers and asked for no change. It confirmed that the store calls its subscribers before `accept` returns, and that a full refresh is what replaces the count.
- Not changed: the wait for the Oracle list accepts any list without the old model. That's older than this commit, and `testChangedListRefreshesOracleListAndAliasLabels` checks the list's content. Source: review.
- Evidence: the refactoring review found nothing that this fix needs. Optional ideas were a new wording of the comment, one more check of the Oracle list and new names for two locals. I left them out because they don't make the test depend less on timing.
- Not shown: the runner's log has only the test's total time, so the order of the two tasks there is a conclusion from the numbers and not something I saw.
