# Run ledger: open a forked Oracle chat in an agent's tab

Request: #653 · Plan: `plan.md` for #653, a local working file

A fork of an agent's Oracle chat was saved, but nothing in the app could open it. The run gives the fork its original's owner and makes both chats reachable from the Oracle popover.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Open the fork | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass; two more reviews by agents on other model families | `fix(agent-mode): open the fork of an agent's Oracle chat` |

## 1. Open the fork

- Decision: the fork gets the agent session of its original as its owner, and the tab's active chat doesn't change. Source: request.
- Decision: the fork doesn't get the original's run ID, although #653 says it gets "the owner of its original". `ask_oracle` without a `chat_id` continues the newest chat of the agent's current run if the tab's active chat isn't one of them, and with the run ID that could be the fork. As before, the agent can't continue the fork with its `chat_id` either, because that needs the same run. Source: orchestrator judgment, after a review finding.
- Decision: an edit in the middle of an agent's chat is sent to its fork while the original stays the active chat. Source: orchestrator judgment.
- Decision: the popover opens the fork through the notification that the links in tool cards use. Closures through the transcript's views would add a parameter to three of them. Source: orchestrator judgment.
- Decision: a menu in the popover lists the tab's chats, in every tab with more than one. For an agent it lists every chat the agent owns, and chats without an owner only if the agent has none. A read-only Context Builder answer has no menu. Once the current run has a chat, the pill offers only that run's chats. Source: orchestrator judgment.
- Decision: the chat on screen is always in the menu, even without messages, so that I can leave it. A group whose primary has no messages left is one entry, its first other Oracle. Source: review finding.
- Decision: while an edit is open, the menu and a group's Oracle buttons are disabled, because showing another chat would discard the edit. Keeping drafts for hidden chats would be new state for a rare case. Source: review finding.
- Decision: a fork counts toward the 50 chats that a relaunch lists, so an older original can drop out of the menu. Its file stays. Source: review finding.
- Decision: while the current run has no chat yet, the pill opens the agent's newest chat, whether it has a run ID or not. Until now it preferred chats without one, which would have been the forks. Source: orchestrator judgment.
- Evidence: all 189 tests pass in the seven suites closest to the change. Five separate runs each undo part of the change. Without the owner, the tests of the fork's owner, the edit and the popover fail. With the switch to the fork, the same three fail. Without the fork's messages in memory, the test of the edit fails. With the original's run ID on the fork, the test of the agent's next question fails. Without the shown chat in the menu and the single entry for a group, the menu's test fails. A throwaway test let the fork's first save end while nothing kept its messages in memory, before the send and during the answer. The edited question and its answer were still in the chat and in its file. Lint, guardrails and the `RepoPrompt` build pass.
- Deferred: the live check in the debug app.
