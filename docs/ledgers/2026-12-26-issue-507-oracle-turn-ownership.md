# Run ledger for Oracle turn ownership

I reproduced #507 in a controlled test. If I asked a second question while the app was still preparing the first, the first request could clear the second request's state and cut off its answer.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Protect the next reply and save interrupted turns | done | `fix(oracle): keep a cancelled turn from stopping the next reply` |

## 1. Protect the next reply and save interrupted turns

I ported the ownership checks from upstream PR 1927. I use the chat's active query ID and streaming state to decide which turn can change the chat. If a late error or stream ending arrives, I can still tell the original caller that its request was cancelled. I kept the existing history format.

I followed the approved plan for interrupted replies. I save the question and partial reply in Stop (`cancelAIResponse`) when I close or stash a tab, switch workspaces or close a window. After the active query clears, the old callback can't save them.

In a temporary test I started a request during file deletion. The workspace became idle with the old code but remained busy with the new checks. At the coordinator's direction, I stop any such request before removing the chat from memory.

I reproduced two more races in tests and got approval for both fixes. On deletion I now clear the active query before stopping the provider, so its callback can't recreate the file. For an ordinary Stop, I skip the save if the reply finished during cancellation.

I ran seven regression cases in [MCPOracleCompletionPolicyTests](../../Tests/RepoPromptTests/MCP/MCPOracleCompletionPolicyTests.swift). Each failed before its fix. After the fixes, the second request returned both chunks, a late error left the transcript intact, and the saved chat kept the interrupted text. Deleting a chat cancelled the new request and left the file absent even when a partial reply arrived. When Stop returned after the reply finished, the saved answer kept its leading spaces and the file contained only the first question and its reply.

I ran that suite along with `OracleContextBuilderTimeoutPersistenceTests`, `OracleTransportActivityPropagationTests` and `MCPAskOracleWorktreeTests`. All 41 tests passed.

An earlier save can still recreate a deleted file (#530). I haven't checked the debug app yet.
