# Ask several Oracles

I want one request to return each model's answer and a follow-up to reach the same models. Each model has a separate chat, called a lane.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Keep running chats and show the primary | Done | `feat(oracle): keep running chats and open the primary` |
| 2. Check a group before continuing it | Done | `feat(oracle): check a group before continuing it` |
| 3. Deliver every answer and show the group status | Done | `feat(oracle): deliver every answer and show group failures` |
| 4. Route requests and stop the group on demand | Done | `feat(oracle): ask every model and continue the saved group` |
| 5. Set the global roster and describe the tools | Done | `feat(settings): set additional Oracles for new conversations` |
| 6. Check lane files and optional arguments | Done | `fix(oracle): recheck lane files and accept null arguments` |

## 1. History and the primary chat

I keep a running group's files through a history listing because its last answer may still be on the way. On the next listing I apply the limit again. I show each lane's position in the session list and open the primary from the Oracle pill. I use the primary's suggested title for siblings that still have their default name. I send one notification if any lane completed.

I ran the history, pill and completion tests before the fix. The first listing deleted both lanes' files, the pill opened a sibling, a stopped group sent a notification and the session list omitted the lane numbers. I also checked that the app didn't notify me when both models failed. The focused suites passed with the fix.

## 2. Continue a group

I read every lane from disk and check the whole group before making any changes. I keep an unsaved local edit and refresh clean copies. I also check the chat again before an ordinary request can rename it, because the active chat can change during model selection.

I saw an ordinary request rename a lane. With the cache alone, I could also continue after I removed a file, and I still saw the old answer after I changed it on disk. I reran the tests with both fixes. Each refusal left the chat files, draft and active chat intact. A later valid request saw the newer answer and kept the local edit.

## 3. Replies and exports

I measure the reply in the format the client requested. If a group exceeds 20,000 estimated tokens, I send a short reply only after I save every answer in one file. Setting `export_response` to `false` keeps them in the reply. If a write fails I also keep the answers inline.

I found a reply that fit in Markdown but exceeded the limit in JSON. The original call returned the long JSON without a file. I also saw a successful tool call hide the group's failure on a card. I tested the reply formats, the file contents and the status of direct and wrapped results.

## 4. Requests and follow-ups

I send a new question to the models in the current Agent Models profile. A preset still picks one model. For a follow-up I use the models saved with the chats, even after I clear the roster. I keep the primary's chat ID when that model fails so I can continue the conversation.

I tried `oracle_send` and `ask_oracle` with two models before connecting them to the group code. Neither started a group. I now check answer order by finishing the second model first. I also read both files back after a model failed before it could answer. I check a stop as the chats open and while both models answer. When I disconnect the caller instead, I reopen both chat files and check the answers before I continue the group.

## 5. Global settings

I set `models.additional_oracle_models` through `app_settings`. I keep the order and allow the same ID twice. I check every ID before I write the list. I clear the list for new conversations with `[]`. This leaves workspace overrides unchanged.

Before adding the key I got an unknown setting error. I also tried to save an option and found that it was a string. I now return each choice as a one-item list. I reloaded the settings file after saving and clearing the list. I checked that a fifth ID, a blank ID, an invalid value or a Persistent model left memory and the file unchanged. I also checked the warning when another writer had changed the file.

I regenerated the canonical schema and compared it with the previous version. Only `app_settings`, `ask_oracle` and `oracle_send` changed.

## 6. Follow-ups and optional arguments

I continue a group only if every chat file still exists and no lane is being deleted when I finish loading the group. A lane can be outside the visible list. I treat a JSON `null` for `chat_id`, `mode` or `model` as an omitted argument.
