# Keep an Oracle answer changed during reload

Fixes #591

| Item | Outcome | Commit |
| --- | --- | --- |
| Keep the live answer when a chat finishes loading | done | `fix(chat): keep an answer changed during reload` |
| Keep the same answer in the cached chat and on disk | done | `fix(chat): save the live answer after a stale reload` |
| Keep the saved messages if the chat was unloaded during a read | done | `fix(chat): load the saved messages after a chat is unloaded` |
| Keep the old turn out of a chat during a resend | done | `fix(chat): preserve a chat emptied during reload` |

`testInactivityTimeoutSettlementPersistsMarkedResponseAcrossReplyPreviewAndReload` failed twice in CI. I delayed the save locally and traced the task that restored the workspace. After the test opened the chat, that task published its header, a chat list entry without the messages. While Context Builder was saving the notice that the answer was partial, the restore task replaced the answer with the old one. The reply, preview and file had the notice. The open chat didn’t.

I now let a header load fill only an empty transcript. For an explicit reload I capture the messages before reading the file. If they change during the read or conversion, I keep the live messages and refresh the display. I check before changing the message list, the message lookup or the next sequence number.

Unloading a chat removes its entry from the message store, so the read can fill it again. Resending the only turn can leave an empty entry. I keep that entry so the read can’t bring the old turn back.

A save that changes only the chat details writes the cached chat to disk. I keep the details from the file and copy the live messages into the cached chat, which the background loader also returns. The next call to `autosaveChatHistory()` still needs to write those messages even though the cached and live answers now match.

In `testReloadKeepsAnAnswerChangedWhileReadingTheChat` I start the load and change the answer before the load can return to the main actor. Loading from a header lost the notice on all three runs before the fix. I reproduced the same loss on a direct file read and included both paths in the test. The original timeout test passed 20 times in a row in one process.

I extended the same regression test to check the cached chat, the returned chat and the file after an ordinary save. Both loads returned the old answer before I updated the cached chat. When I left the chat out of `staleAutosaveBaselines`, `autosaveChatHistory()` skipped the write in both cases. The extended test passed 20 times in a row in one process with the fix.

I also simulated a workspace restore while opening a chat. Before the fix, starting New Chat saved the old answer over the file that had the notice. With the fix, the notice stayed in the open chat and on disk.

The branch head is the last commit in the table, immediately after `3d7bea50b`. The focused suites cover 137 tests and the full `pr-ready` run covers 2,623.
