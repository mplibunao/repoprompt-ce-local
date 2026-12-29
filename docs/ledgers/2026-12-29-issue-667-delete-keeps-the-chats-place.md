# Run ledger: deleting a message keeps the chat's place

Request: #667 · Plan: none, one rule in two places

Deleting a message in an older Oracle chat made it the newest one, and the agent's next question went there. Now a chat's time moves only when a question or an answer is new or changed.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The chat's time | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(oracle): keep a chat's place when a message is deleted` |

## 1. The chat's time

- Decision: a save sets the current time only if a question or an answer is new or changed. The window compares with the chat's row, and the write compares with the file. Both need the rule, because the row takes its time from the file when the chats are loaded again. Source: request, and orchestrator judgment for the rule.
- Decision: the end of a group's turn counts as an answer, in the window and in the file. The popover lists a group at the time of its first chat, and the last answer can come from another one. Source: review finding.
- Decision: when a group's last save is written, the row takes the saved messages only if its own haven't changed meanwhile. The old check compared times, and a delete no longer moves the time. Source: review finding.
- Decision: a chat whose file is missing keeps its own time when it's written again. Source: review finding.
- Decision: a change of only the selected files, the prompts, the model or the preset no longer moves the chat to the top either. Such a save could redirect the agent's question the same way. Source: request.
- Decision: the way an agent's next chat is picked stays as it is. Source: orchestrator judgment.
- Decision: the chat list that agents get still shows the file's own modification time, so a delete shows there. It doesn't decide where a question goes. Source: request.
- Evidence: all 217 tests in the eight affected suites pass, and so do lint, guardrails and the `RepoPrompt` build. With the old rule back in the window, the agent's question goes to the older chat after the delete. With it back in the file, that happens after the chats are loaded again. Without either of the two group fixes, the new test of a group's last save fails.
- Not checked yet: the debug app.
