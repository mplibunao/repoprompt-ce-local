# Ask several Oracles

I want one request to return each model's answer and a follow-up to reach the same models. Each model has a separate chat, called a lane.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Keep running chats and show the primary | Done | `feat(oracle): keep running chats and open the primary` |
| 2. Check a group before continuing it | Done | `feat(oracle): check a group before continuing it` |
| 3. Deliver every answer and show the group status | Pending | |
| 4. Route requests and stop the group on demand | Pending | |
| 5. Set the global roster and describe the tools | Pending | |

## 1. History and the primary chat

I keep a running group's files through a history listing because its last answer may still be on the way. On the next listing I apply the limit again. I show each lane's position in the session list and open the primary from the Oracle pill. I use the primary's suggested title for siblings that still have their default name. I send one notification if any lane completed.

I ran the history, pill and completion tests before the fix. The first listing deleted both lanes' files, the pill opened a sibling, a stopped group sent a notification and the session list omitted the lane numbers. I also checked that the app didn't notify me when both models failed. The focused suites passed with the fix.

## 2. Continue a group

I read every lane from disk and check the whole group before making any changes. I keep an unsaved local edit and refresh clean copies. I also check the chat again before an ordinary request can rename it, because the active chat can change during model selection.

I saw an ordinary request rename a lane. With the cache alone, I could also continue after I removed a file, and I still saw the old answer after I changed it on disk. I reran the tests with both fixes. Each refusal left the chat files, draft and active chat intact. A later valid request saw the newer answer and kept the local edit.
