# Run ledger: deleting an answer during a group's last save

Request: #700 · Plan: kept locally, accepted before the work started

If an answer was deleted while a group's last save or the save after a Context Builder timeout was written, the app saved the chat again with the current time. The agent's next question without a `chat_id` then went to that chat. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The second save | done | pair · Orchestrate 1/1 (#700): a chat's place after a deletion during a save | `fix(oracle): keep a chat's place when its answer is deleted during a save` |

## 1. The second save

- Decision: the second save uses the comparison of ordinary saves. Only a new or changed message moves the chat's time in the window. In the file, the end of a group's turn moves it, too. Taking back a group's result doesn't. Source: request and approved plan.
- Decision: the time of a result that was already written stays, because the turn did end then. Source: approved plan. In a group, the window's row takes that time even if the answer is gone when the save returns. Without it, the next question could go to another chat before a reload than after it. Source: review finding.
- Decision: a turn that arrives during the first save after a timeout keeps its later time. Source: approved plan.
- Decision: the first save after a timeout now works like the second. The row gets the answer first and is then saved. Before, the row lacked the answer until the save returned, so deleting the question meanwhile made the answer look new and moved the chat's time in the window. An earlier version of this fix had caused that. If this save fails, the window keeps the answer as unsaved, as after any other failed save. Source: review finding, after a test run showed that no test covered the comparison in the second save.
- Decision: both saves after a timeout clear their own mark for unsaved changes after they succeed. A mark that a later change has set stays, and so does the mark after a failed save. This is the comment on #645. It is fixed here because it is about the same saves. Source: approved plan.
- Decision: a group's last save clears the mark that an earlier failed save left, because it has written the same row. Source: review finding.
- Decision: a new question that arrives during either save after a timeout moves the chat's time in the window, too. Until the review, only the file got the new time. Source: review finding.
- Decision: a save after a timeout marks a chat as unsaved only if it changes the chat's row. A change that another save had already written could otherwise leave a mark that no save clears. The chat then stayed in memory and didn't show another window's turns. Source: review finding.
- Decision: the second save keeps its comparison, although no test fails without it. A deletion has already saved the row by then. Only an edit of the chat's first or last question can bring a pure removal there, and the edited question moves the time a moment later anyway. Source: refactor analysis.
- Decision: the rule for moving a chat's time stands in one place, `movesChat(from:)` on a list of stored messages. The window's saves and the file use it, so they can't drift apart. Source: refactor analysis.
- Decision: the test for the group's last save takes the expected time of the file before the deletion. It took it after the deletion's own save, so it couldn't notice if that save moved the time. Source: refactor analysis.
- Deferred: `saveRow` and `saveSessionRow` both mark a row and save it, but one is awaited and reports failures, and the other runs in the background. Joining them would change code from before this fix. Source: refactor analysis.
- Evidence: six new tests cover deletions, a question and edits during the saves of a group and after a timeout, and failed saves. Three existing tests now also check the chat's time or its mark for unsaved changes. Eleven parts of the change and the comparison of ordinary saves were switched off one at a time, and at least one test fails without each. 257 tests in eight suites pass, and the product builds.
- Evidence: before this run, all 405 tests in 16 suites passed on build 90, together with the other five Oracle fixes of this stack.
- Review: two Oracles reviewed the change in one review and six follow-ups, and had no findings at the end. Two more rounds after the refactoring confirmed that it lost nothing.
- Known limit: if the answer is removed after a timeout and before the first save has reached the file, the window has the time of that save, and the file keeps the time of the save just before it. Closing the gap would need a save that reports whether it moved the time. Source: review finding.
- Known limit: if the window doesn't hold the messages in the chat's row, it can't compare them, and the second save moves the time. The chat has to be shown for its answer to be deleted, so no way to reach this is known.
- Evidence: in the debug app, deleting an old answer didn't move its chat, and the agent's next question went to the other chat. After a relaunch, the chat was still older than the other one.
- Not checked in the debug app: a deletion within the save itself, which needs a click within milliseconds. The tests force it. The popover has no Delete for an additional Oracle's answer, so that case is covered only by a test, too.
