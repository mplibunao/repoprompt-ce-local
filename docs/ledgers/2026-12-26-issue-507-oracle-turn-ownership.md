# Run ledger for Oracle turn ownership

I reproduced #507 in a controlled test. If I asked a second question while the app was still preparing the first, the first request could clear the second request's state and cut off its answer.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Protect the next reply and save interrupted turns | done | `fix(oracle): keep a cancelled turn from stopping the next reply` |
| 2. Keep cancellation and deletion from saving the wrong transcript | done | `fix(oracle): protect chat history during cancellation and deletion` |
| 3. Stop late streams and preserve new chats | done | `fix(oracle): stop late streams and preserve new chats` |
| 4. Stop a chat created in the second tab while the first tab closes | done | `fix(oracle): stop new chats when closing several tabs` |

## 1. Protect the next reply and save interrupted turns

I ported the ownership checks from upstream PR 1927. I use the chat's active query ID and streaming state to decide which turn can change the chat. If a late error or stream ending arrives, I can still tell the original caller that its request was cancelled. I kept the existing history format.

I followed the approved plan for interrupted replies. I save the question and partial reply in Stop (`cancelAIResponse`) when I close or stash a tab, switch workspaces or close a window. After the active query clears, the old callback can't save them.

In a temporary test I started a request during file deletion. The workspace became idle with the old code but remained busy with the new checks. At the coordinator's direction, I stop any such request before removing the chat from memory.

I reproduced two more races in tests and got approval for both fixes. On deletion I now clear the active query before stopping the provider, so its callback can't recreate the file. For an ordinary Stop, I skip the save if the reply finished during cancellation.

I ran seven regression cases in [MCPOracleCompletionPolicyTests](../../Tests/RepoPromptTests/MCP/MCPOracleCompletionPolicyTests.swift). Each failed before its fix. After the fixes, the second request returned both chunks, a late error left the transcript intact, and the saved chat kept the interrupted text. Deleting a chat cancelled the new request and left the file absent even when a partial reply arrived. When Stop returned after the reply finished, the saved answer kept its leading spaces and the file contained only the first question and its reply.

I ran that suite along with `OracleContextBuilderTimeoutPersistenceTests`, `OracleTransportActivityPropagationTests` and `MCPAskOracleWorktreeTests`. All 41 tests passed.

## 2. Keep cancellation and deletion from saving the wrong transcript

I could bring back a deleted chat by starting a fresh one while deletion was waiting for the provider. Starting a chat saves the outgoing one. I now refuse new saves for the chat being deleted until I remove it from memory. I also check that the chat still exists after a follow-up stops the previous turn.

I reproduced each failure in `MCPOracleCompletionPolicyTests` before making the fixes.

- Neither starting a fresh chat nor finishing a reply during deletion recreated the file. A follow-up that resumed after removal left the chat idle.
- When I sent a follow-up while Stop was reporting cancellation, only the first question was on disk. The follow-up got its full answer.
- Closing a tab and cancelling all streams both stopped a replacement in the same chat. A different chat started during workspace cancellation kept its busy indicator and active tab.
- The saved partial answer kept its four leading spaces and trailing newline.

I ran the four suites above and `WorkspaceSwitchPresentationTests`. All 51 tests passed. I haven't checked the debug app yet.

I left #530 open. A save scheduled before deletion can still write its copy after I remove the chat and lift the restriction. In a temporary test I paused a rename after it captured the chat. I deleted the chat and verified that the file was gone before releasing the save. The renamed chat reappeared after a reload. Clear All Chats also leaves earlier saves pending.

## 3. Stop late streams and preserve new chats

While Stop was notifying the caller about a blank reply, I could still submit the cancelled prompt or start reading a stream that opened late. I now require the turn's completion policy for both operations and for handling errors or finishing the answer. Stop can still use the query ID to remove the blank reply.

I also reproduced a missed cancellation by starting a follow-up in the first chat while the second was stopping. Tab close and Cancel All now recheck earlier chats after each wait.

I called `oracle_send` with `new_chat: true` while deleting a matching blank chat. It reused the chat I was deleting and lost the answer. After I excluded that chat from reuse, the call returned a different ID and I could read the new answer from disk after deletion.

All 54 tests in the five suites passed. In a temporary check I also confirmed that the task manager recorded cancellation for the exact stream ID that opened late. I haven't checked a live provider.

## 4. Stop a chat created in the second tab while the first tab closes

In my two-tab test the new turn kept running after both tabs closed. I now collect each tab's chat IDs when I reach it and recheck all IDs collected so far. The test passed. Workspace cancellation still uses its original list.
