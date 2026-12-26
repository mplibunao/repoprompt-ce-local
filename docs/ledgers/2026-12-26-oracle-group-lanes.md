# Run several Oracle chats together

I want a separate chat for each Oracle, including its question and any partial answer if I stop it. This part of the port prepares those chats. The tools still ask one Oracle.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Keep a failed request in order after reload | Done | `fix(oracle): keep failed requests in order after reload` |
| 2. Run, stop and save a group | Pending | |

## 1. Failed requests

I reused the failed send cleanup from upstream PR 1099. A model that can't run still gets a question and an error. I give the error the next sequence number because the chat sorts by that number on reload. The same rule covers a provider error with no reply bubble.

I ran `testUnavailableModelKeepsItsErrorAfterTheQuestionOnReload` on `5357af914`. The second request's error appeared between the first question and its answer. The chat also showed the MCP label after the request failed. With the fix the label cleared, the error followed the second question on disk and after reload, and the third request got an answer.
