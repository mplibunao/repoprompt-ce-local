# Run ledger: an Oracle streaming test that could fail

Request: #710 · Plan: kept locally, accepted before the work started

`testStreamDeltasNotifyOnlyTheAddressedTranscript` failed once in a full run. The fault was in the test's setup. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The test's setup | done | engineer · Orchestrate 1/1 (#710): the streaming test's setup | `test(oracle): bind the streaming test's tab to the chat it checks` |

## 1. The test's setup

- Finding: the fixture queues a tab change, and the test replaced the tab's chats without binding the tab to one of them. When the tab change arrives late, the app shows the newest chat. The test then compared chat 0's answer with the list of chat 2. This comes from reading the code. The order of events in the failed run wasn't recorded.
- Decision: the fix is only in the test. The current chat and its list change together in the app, so it never showed another chat's answer in the current chat's list. Source: approved plan.
- Decision: the test applies a late tab change itself, after the first words have arrived, so that it doesn't depend on timing. Source: approved plan.
- Decision: the helper that delivers a word also checks the current chat and the shown list, for every word and every chat. Until the review, the first three words had no such check, and the late tab change after them could have hidden an earlier wrong switch. Source: review finding.
- Decision: nothing to refactor. A helper for the binding shared with another suite would save two lines that this test uses once. `switchToSession` in place of the binding would bring the race back, because it writes the binding only after two suspensions. Source: refactor analysis.
- Evidence: the finished test passes, and so do all 31 tests of its suite. The test fails with the old setup, without the binding, and when another chat is shown during the first words.
- Evidence: before the last edit, the test passed 119 times in a row. In 100 of these runs, another worktree was compiling the app from the start of the run to its end, as the issue asks.
- Review: two Oracles reviewed the change twice. The second time, only nits were left.
- Known limit: other tests that set the current chat directly can have the same gap.
