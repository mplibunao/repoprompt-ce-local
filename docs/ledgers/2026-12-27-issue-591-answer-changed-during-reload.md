# Keep an Oracle answer changed during reload

Fixes #591

| Item | Outcome | Commit |
| --- | --- | --- |
| Keep the live answer when a chat finishes loading | done | `fix(chat): keep an answer changed during reload` |

`testInactivityTimeoutSettlementPersistsMarkedResponseAcrossReplyPreviewAndReload` failed twice in CI. I delayed the save locally and traced the task that restored the workspace. After the test opened the chat, that task published its header, a chat list entry without the messages. While I was saving the answer with the notice that the answer was partial, the restore task replaced it with the old answer. The reply, preview and file had the notice. The open chat didn’t.

I now let a header load fill only an empty transcript. For an explicit reload I capture the messages before reading the file. If they change during the read or conversion, I keep the live messages and refresh the display. I check before changing the message list, the message lookup or the next sequence number.

In `testReloadKeepsAnAnswerChangedWhileReadingTheChat` I start the load and change the answer before the load can return to the main actor. Loading from a header lost the notice on all three runs before the fix. I reproduced the same loss on a direct file read and included both paths in the test. The new test and the original timeout test each passed 20 times in a row in one process.

I also simulated a workspace restore while opening a chat. Before the fix, starting New Chat saved the old answer over the file that had the notice. With the fix, the notice stayed in the open chat and on disk.
