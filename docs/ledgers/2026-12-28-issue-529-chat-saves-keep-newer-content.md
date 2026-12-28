# Run ledger: chat saves that keep newer content

Request: #529, #577, #530, #617 · Plan: `plan.md` for #529, a local working file

An Oracle chat's save must not undo something newer: a turn or a rename from another window, a message's original time, or a deletion.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Leave an unchanged chat alone and keep message times | done | pair, one for the item | `fix(oracle): leave an unchanged chat alone and keep message times` |
| 2. Merge each save into the current file | done | pair, one for the item and its fixes; pair, one for the review | `fix(oracle): merge each chat save into the current file` |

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
- Decision: a rename, a move to another tab and a new owner save only those details, so they can't write a copy without messages (#617). They leave `savedAt` alone, and a chat without a file waits for its first save. Source: approved plan. Leaving `savedAt` alone is orchestrator judgment.
- Decision: the writer refuses a chat that the app deleted, but only while its file is missing. An open chat whose file is gone for another reason is written again. A chat that was never loaded can't write. Source: request.
- Decision: #530 also asks for a clear error for a question sent to a chat during its deletion. I left that out, because nothing in the app deletes an Oracle chat today. Source: request.
- Decision: the writer handles a window's saves in the order the window made them. In a small trial, two saves often swapped places when the call first moved to the service's own actor. The call now stays on the caller's actor until the write is in the queue. Source: orchestrator judgment.
- Decision: a fork saves only the original's details, because a full save wrote this window's older model and file selection over the file. A row that changes during its first save now gets its message count, so the chat doesn't look blank. The record computes its hashes before it takes the lock. Source: review findings. A fork also clears the one-time skip after a workspace switch, because an original whose first save had failed was otherwise never saved. Source: a check of the first fix.
- Evidence: 10 new or changed tests failed on the old sources for the intended reasons. The tests added later each fail without their fix. The change to the lock has no test, because its result is the same. With the change, all 346 tests passed in the 15 suites that cover Oracle chats, Context Builder, chat history and workspaces.
- Evidence: a save of a chat with 600 messages (2.7 MB, debug build, 20 saves) went from 13.0 to 22.6 ms for an open chat and from 15.1 to 20.0 ms for a chat in the list, both medians. It runs off the main thread, and no save runs while an answer streams in.
- Evidence: the review also looked for code that can go. I removed five lines that only tests used. A guard it called redundant stays, because a test fails without it.
- Deferred: the live check with two windows in the debug app.
- Deferred: a group's result status isn't merged, so an older window can set it back. It isn't one of the four details the request names.
- Deferred: a chat that one window moved or claimed can't be opened again in the other until that window reads its list again.
- Deferred: if a file is removed by hand while two windows have its chat open, a turn that only one window knows can be lost.
- Deferred: a fork keeps the original's message IDs, and deleting a copied message in the original can delete it from the fork. This was there before and needs its own issue.
