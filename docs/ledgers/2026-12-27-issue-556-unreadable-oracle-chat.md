# Oracle chats that can't be loaded

If the app lists an Oracle chat but can't read its messages, I want a follow-up to stop before it reaches the model and leave the chat's file alone (#556).

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Refuse the follow-up and protect the file | done | `fix(oracle): never continue or save over a chat that didn't load` |

## 1. Refuse the follow-up and protect the file

The chat list reads only the header of each file, so a chat can appear there even if its messages can't be decoded. Below, a listed chat is one with only its header in memory. `ChatSession.messageCount` is set on a listed chat and keeps its value when a new message is added. A full read now leaves the count empty, and the save can tell the two kinds apart.

**The save.** Every write goes through `ChatDataService.saveChatSession`. If `messageCount` is set and the file already has messages, at least one of their IDs must be in the chat I'm saving. The count alone isn't enough, because a loaded chat in the background goes back to being listed after a save while its messages stay in memory.

**The send.** Before `sendMessage` adds the question to a listed chat, it loads the messages, even if the count is 0. If the load fails, it refuses the question. `oracle_send` and `ask_oracle` say that the chat could not be loaded and that its saved file has not been changed. The wording follows the one for Agent Mode chats from #540. A follow-up to a group already required every chat to load, and its error now says that the saved chats have not been changed.

**The message box.** It can't reach a chat that isn't loaded. The Agent Mode composer sends to the agent. Editing or resending an Oracle question starts from a message that's already on screen.

### An empty chat that has since been answered

While tracing the count I found a second way to lose an answer. A chat saved without messages has a count of 0 when it's listed. The count stayed 0 after the first answer, so New Chat and Context Builder could take the answered chat for a blank one. I now clear the count after a save, stop writing it to the file and count the messages in files that have an old value. New Chat also skips a blank chat whose file is gone. Otherwise a caller who follows the error's advice to set `new_chat: true` could get that chat again.

### Before and after

I ran the four new tests against the sources of `41d56e8e8`, the commit on `main` I started from. A check from #498 already refused follow-ups through `oracle_send` and `ask_oracle` to a listed chat, and those files didn't change. All four tests failed:

| Test | What failed |
| --- | --- |
| `testSendLoadsAListedChatAndRefusesItIfTheLoadFails` | A send straight to a listed chat was accepted and changed the damaged file. With the file repaired, the next save contained only the new question and its error. The earlier answer was gone. |
| `testSaveRefusesToReplaceMessagesThatWereNeverLoaded` | A save replaced the earlier question with the new one. A file with an old count of 0 was listed as empty. |
| `testEmptyListedChatKeepsItsFirstTurnAndIsNoLongerBlank` | New Chat returned the chat that already had an answer, and a blank chat whose file was gone. |
| `testFollowUpRefusesAChatThatCannotBeLoadedAndLeavesItsFile` | In all 12 combinations of tool, foreground or background, and way of naming the chat, the error didn't say that the chat could not be loaded or that its file was unchanged. |

With the change, all 288 tests passed in the 13 suites that cover Oracle chats, Context Builder follow-ups and chat history.

My first version refused every listed chat whose messages weren't in memory. `testStopLeavesTheSiblingAndTheNextQueryAnswering` and `testTabCloseAndCancelAllRecheckEarlierChatsWhileStoppingAnother` then failed. Both send to a background chat that was unloaded after its own save, and its file is readable. So `sendMessage` loads the chat before it decides.

A review of the diff looked for a sender that still saves over a chat that was never loaded and found none. It showed that a count of 0 can be out of date, so a send also loads a chat that looks empty.

## Limits

If the header can't be read either, the app doesn't list the chat. A follow-up without `chat_id` then starts a new chat with its own file. With the full `chat_id` it's refused with the new error.

If I rename a new background chat or move it to another tab while its first save is still running, the second save can write an empty file. I found this by reading the code and haven't reproduced it. It happens without a failed load and without this change.
