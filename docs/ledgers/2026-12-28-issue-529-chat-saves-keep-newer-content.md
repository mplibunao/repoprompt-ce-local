# Run ledger: chat saves that keep newer content

Request: #529, #577, #530, #617 · Plan: `plan.md` for #529, a local working file

An Oracle chat's save must not undo something newer: a turn or a rename from another window, a message's original time, or a deletion.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Leave an unchanged chat alone and keep message times | done | pair, one for the item | `fix(oracle): leave an unchanged chat alone and keep message times` |
| 2. Merge each save into the current file | pending | | |

## 1. Leave an unchanged chat alone and keep message times

- Decision: opening a blank tab goes through the ordinary check for changes instead of forcing a save (#577). Source: approved plan.
- Decision: the check now compares every stored field of every message. It used to compare the number of messages and the text of the last one. Source: approved plan, widened from the text to all fields by orchestrator judgment, so that late token counts are saved too.
- Decision: a chat with messages but no file counts as changed. A fork has no file until its first save, and only the forced save used to write it. Source: a test run with nothing but the forced save dropped.
- Decision: if the save that repairs a Context Builder answer fails, the chat stays marked as unsaved. Otherwise the list entry already matches the live messages, and leaving the chat would skip the save. Source: the same test run.
- Decision: a message's time is when it was created. For an answer that's when its request was sent. Source: approved plan.
- Evidence: on the old sources the file of an unedited chat was rewritten when I opened a blank tab, and old and copied messages got the time of the save. With the change, all 237 tests passed in the 11 suites that cover Oracle chats, Context Builder follow-ups and chat history.
