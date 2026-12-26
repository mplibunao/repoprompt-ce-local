# Unanswered Oracle questions

When I cancelled an Oracle request before any text arrived, the model could
answer it on my next turn (#554).

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Mark unanswered questions in the request | done | `fix(oracle): mark unanswered questions in follow-up requests` |

## 1. Mark unanswered questions in the request

I kept the earlier question so I can refer to it in a follow-up, as #554
requires. In `OracleViewModel.buildConversationEntries` I add an assistant
line between consecutive user messages only when sending the chat. A partial
reply already separates the questions.

I ran `MCPOracleCompletionPolicyTests.testFollowUpMarksOnlyUnansweredQuestionsInTheProviderRequest`
before and after the change. Before the fix, the request ended in two user
messages. After it, the request had the line between them and the chat still
had both questions together. The requests after a full or partial reply
matched the original roles and text in both runs.
