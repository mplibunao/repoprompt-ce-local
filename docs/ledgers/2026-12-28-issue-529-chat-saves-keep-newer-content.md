# Run ledger: chat saves that keep newer content

Request: #529, #577, #530, #617 · Plan: `plan.md` for #529, a local working file

An Oracle chat's save must not undo something newer: a turn or a rename from another window, a message's original time, or a deletion.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Leave an unchanged chat alone and keep message times | done | pair, one for the item | `fix(oracle): leave an unchanged chat alone and keep message times` |
| 2. Merge each save into the current file | done | pair, one for the item and its fixes; pair, one for the review | `fix(oracle): merge each chat save into the current file` |
| 3. Keep a group's later result status | done | none, written by the orchestrator; pair, one for the review | `fix(oracle): keep a group's result status from a later request`, `refactor(oracle): remove unused parts of the chat save`, `refactor(oracle): share the save of a chat's new tab or owner`, `fix(oracle): save a change that a running save would undo`, `fix(oracle): keep the newest state when saves overlap`, `fix(oracle): keep a background chat loaded until it's saved` |

## 1. Leave an unchanged chat alone and keep message times

- Decision: opening a blank tab goes through the ordinary check for changes instead of forcing a save (#577). Source: approved plan.
- Decision: the check now compares every stored field of every message. It used to compare the number of messages and the text of the last one. Source: approved plan, widened from the text to all fields by orchestrator judgment, so that late token counts are saved too.
- Decision: a chat with messages but no file counts as changed. A fork has no file until its first save, and only the forced save used to write it. Source: a test run with nothing but the forced save dropped.
- Decision: if the save that repairs a Context Builder answer fails, the chat stays marked as unsaved. Otherwise the list entry already matches the live messages, and leaving the chat would skip the save. Source: the same test run.
- Decision: a message's time is when it was created. For an answer that's when its request was sent. Source: approved plan.
- Evidence: on the old sources the file of an unedited chat was rewritten when I opened a blank tab, and old and copied messages got the time of the save. With the change, all 237 tests passed in the 11 suites that cover Oracle chats, Context Builder follow-ups and chat history.

## 2. Merge each save into the current file

- Decision: each loaded chat keeps a record in memory of what this window last read or wrote, and the writer uses it to merge message by message. One version number per file wouldn't show which window had changed what. The record replaces the check that #556 added to the save. A file that can't be decoded still refuses the save. Source: approved plan.
- Decision: a save keeps the file's name, tab and two owner IDs unless this window changed them. Source: request.
- Decision: a rename, a move to another tab and a new owner save only those details, so they can't write a copy without messages (#617). They leave `savedAt` alone, and a chat without a file waits for its first save. Source: approved plan. Leaving `savedAt` alone is orchestrator judgment. The app can no longer rename a chat during its first save, because `oracle_send` refuses `chat_name` and a name from the model's answer is set before the save starts. A new tab can still arrive during that save.
- Decision: the writer refuses a chat that the app deleted, but only while its file is missing. An open chat whose file is gone for another reason is written again. A chat that was never loaded can't write. Source: request.
- Decision: #530 also asks for a clear error for a question sent to a chat during its deletion. I left that out, because nothing in the app deletes an Oracle chat today. Source: request.
- Decision: the writer handles a window's saves in the order the window made them. In a small trial, two saves often swapped places when the call first moved to the service's own actor. The call now stays on the caller's actor until the write is in the queue. Source: orchestrator judgment.
- Decision: a fork saves only the original's details, because a full save wrote this window's older model and file selection over the file. A row that changes during its first save now gets its message count, so the chat doesn't look blank. The record computes its hashes before it takes the lock. Source: review findings. A fork also clears the one-time skip after a workspace switch, because an original whose first save had failed was otherwise never saved. Source: a check of the first fix.
- Evidence: 10 new or changed tests failed on the old sources for the intended reasons. The tests added later each fail without their fix. The change to the lock has no test, because its result is the same. With the change, all 346 tests passed in the 15 suites that cover Oracle chats, Context Builder, chat history and workspaces.
- Evidence: a save of a chat with 600 messages (2.7 MB, debug build, 20 saves) went from 13.0 to 22.6 ms for an open chat and from 15.1 to 20.0 ms for a chat in the list, both medians. It runs off the main thread, and no save runs while an answer streams in.
- Evidence: the review also looked for code that can go. I removed five lines that only tests used. A guard it called redundant stays, because a test fails without it.
- Deferred: the live check with two windows in the debug app.
- Decision: two rare cases stay as they are. A chat that one window moved or claimed can't be opened again in the other until that window reads its list again. If a file is removed by hand while two windows have its chat open, a turn that only one window knows can be lost. Source: review findings, accepted in the request.
- Deferred: #639, a delete in a chat can remove the message from its fork.

## 3. Keep a group's later result status

- Decision: the status of a group's last request joins the details that the record compares. A save keeps the file's status unless this window changed it. Source: request, after a second review of items 1 and 2.
- Decision: an empty status counts as a value, because a new question clears the old one. Falling back to the file's status only when this window has none would still let an older window put back the status of an earlier request. Source: request.
- Decision: a save of only the name, tab or owner leaves the status alone. During a group's answer the status is already empty in memory, but the file still has the earlier turn. Source: review finding.
- Decision: after a separate refactor pass I removed an unused parameter and an unused error case, and corrected three comments. The three identical saves of a new tab or owner are now one function. Behavior is the same. Source: refactor findings.
- Decision: while an autosave of a chat is running, the next one is never skipped as unchanged. The check compared the chat with its state before the running save, so a deleted question, a deselected prompt or a model set back could stay in the file. A forced save only for deletions would have left the other two. Source: finding of a third review; the wider rule is orchestrator judgment.
- Decision: a chat's row in memory takes the state of an autosave when that save starts. It used to take it when the save ended, and only if nothing else had changed the row. After two overlapping saves, or a rename during a save, the row kept an older state, and leaving the chat wrote that state to the file. One ID per chat marks a row that can be newer than its file, and replaces the two earlier marks. Source: finding of the same review for overlapping saves; the rename case and the rule are orchestrator judgment.
- Decision: a chat whose row can be newer than its file stays in memory. The app could unload a background chat before its last save had ended, and the next question then went out without the last turn. A chat whose saves keep failing stays too, because no other copy of the turn exists. Deleting a chat and changing the workspace still drop it. Source: review finding.
- Decision: the model, the selected files and the prompts of a chat still come from the window that saves last. Source: request.
- Evidence: on the old sources the new test failed at both steps, after a new question and after its answers: the older window put its status back. With the change, all 175 tests passed in the six suites that cover chat history and Oracle chats.
