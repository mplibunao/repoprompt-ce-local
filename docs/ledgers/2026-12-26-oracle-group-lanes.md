# Run several Oracle chats together

I want a separate chat for each Oracle, including its question and any partial answer if I stop it. This part of the port prepares those chats. The tools still ask one Oracle.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Keep a failed request in order after reload | Done | `fix(oracle): keep failed requests in order after reload` |
| 2. Run, stop and save a group | Done | `feat(oracle): run and save a group of Oracle chats` |

## 1. Failed requests

I reused the failed send cleanup from upstream PR 1099. A model that can't run still gets a question and an error. I give the error the next sequence number because the chat sorts by that number on reload. The same rule covers a provider error with no reply bubble.

I ran `testUnavailableModelKeepsItsErrorAfterTheQuestionOnReload` on `5357af914`. The second request's error appeared between the first question and its answer. The chat also showed the MCP label after the request failed. With the fix the label cleared, the error followed the second question on disk and after reload, and the third request got an answer.

## 2. Run, stop and save a group

I used the chat path from upstream PR 884 and kept partial text as in upstream PR 1099. Each lane gets a separate chat. I keep the primary chat active and use its name for the tab. I send one notification after the group finishes saving.

I stop a query by its ID because the same chat may already have a new question. I relied on #547 to reject a stream that opens during a stop. I check for cancellation before adding the question. The next part of the port will use #553 to distinguish a stop from a lost client.

I clear an earlier outcome when I add the new group question. I wait for pending saves, check that the answer still belongs to the chat, and wait for the final write. If I lose the turn ID on restart, I show an outcome only if the saved chats agree on the turn.

I ran `MCPOracleCompletionPolicyTests/testGroup` with temporary regressions. I saw the following failures before removing the changes.

- An unregistered query kept streaming, a stop cancelled a later question, and a late provider stream escaped the stop.
- A faster lane renamed the tab. An ordinary chat reused a lane.
- I lost partial text on a failed stream. After an interruption, the chat showed the previous outcome. A refused save left an outcome in memory.

I also reproduced a missing provider ID and an empty answer reported as a provider error. When I removed an answer during the final write, the file still pointed to it. I now wait for the same corrective write that Context Builder uses when an answer disappears.

I removed the temporary regressions and ran all 38 tests in `MCPOracleCompletionPolicyTests`. They passed.

I found a difference in the live checks on `5357af914`. The Oracle popover shows the transcript and lets me edit a question. It has no Stop button or separate input box. For the candidate check I specified Cancel in the MCP Server popover and closing a tab. Editing and submitting the second question exercises a failed send after an earlier answer.
