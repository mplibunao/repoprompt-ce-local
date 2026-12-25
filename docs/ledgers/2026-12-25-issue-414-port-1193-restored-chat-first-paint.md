# Run ledger: port upstream PR 1193, loading state for a restored chat

Request: distribution issues #414 and #444 · Plan: `1193-restored-chat-first-paint-2026-12-25.md`

Re-implement the transcript part of upstream PR 1193 (squash commit `0e014683c`): while a saved Agent chat loads, the transcript pane shows a loading state instead of the new-chat screen, and a load that fails says so and offers Retry. Also port the part of upstream PR 1363 (squash commit `8b47b8ad1`) that refuses to save a chat whose load failed, so its file stays as it was.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Pane state, load endings, and publication | done | pair · Restored chat review; engineer · Refactor: 1193 item 1 load endings | `fix(agent-mode): tell a saved chat that is loading or failed from a new one` |
| 2. Refuse to save a chat that isn't loaded | pending | | |
| 3. New chats, workspace switches, and the view | pending | | |
| 4. Independent review and full check | pending | | |
| 5. Live checks | pending | | |

## 1. Pane state, load endings, and publication

- Decision: a chat with no saved file shows the new-chat screen, and upstream's "could not be found" state is left out. Of 295 linked tabs in the owner's workspaces, 17 have no file. A link alone proves nothing, because "+", a chat created over MCP, and an agent run that links its parent tab all create one before anything is saved. The session index is rebuilt from the files on disk, and the saved MCP run records cover only MCP runs, so nothing tells a lost chat from one that was never saved. Source: coordinator's rule that the state needs positive evidence, and a check of the saved data.
- Decision: a failed load is recorded as the link that failed, and it stays recorded until the tab gets a new link or a load succeeds. Clear Chat and new rows leave it in place, because the saved file is still there and unread. Source: orchestrator judgment, for #444.
- Decision: a load that finds a file but can't apply it counts as failed, even when the chat gained rows meanwhile. The old code had a branch that kept those rows and called the chat loaded, so the next save would have replaced the saved chat with them. Nothing could reach that branch, and this change deletes it. Source: orchestrator judgment, for #444.
- Decision: the pane reports a failed load even when the chat has rows, because the rows would hide the reason and the Retry button. Source: orchestrator judgment.
- Decision: every load ends in a state the user can act on, including one that a refused deep link interrupts. This is the counterpart of upstream PR 1891, the fix for a loading state that never ended in upstream PR 1193. Source: approved plan.
- Decision: "+" opens a new chat while the current one shows that it couldn't be loaded. Upstream PR 1193 doesn't change this. Source: approved plan.
- Evidence: the five tests of `AgentTranscriptRestorationBindingTests` fail with the old rule for choosing the pane and pass with this change. A throwaway test showed that a message added after a failed load replaced a 7-byte unreadable file with a 1,503-byte one. A model change alone didn't, because it doesn't mark the chat as changed.
- Refactor: two identical load checks now share one function, and the tests share one wait helper. The review also suggested skipping the call that applies a tab's settings before its load. Declined, because the composer takes the tab's agent and model from that call.
- Left untested: a canceled load that ends late must not clear the task of the load that replaced it. Nothing starts a second load on such a tab today, so a test couldn't tell broken from fixed.
