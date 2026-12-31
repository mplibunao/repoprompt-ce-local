# Run ledger: Delete only the confirmed chats

Request: #734 · Plan: `plan.md`, a local working file

Deleting a chat also deleted other chats that had used the same tab, and after a workspace rename it could delete both copies of a chat. This run makes every command that deletes or closes chats act only on the ones the user or the agent chose. The confirmation wording and counts, and refreshing the list after a refused row command, are later work under #734.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Delete only the confirmed chats | done | builder sessions for the first seven commits; one pair session for the review; one engineer session for the refactor pass | `fix(sidebar): delete chats by ID and keep Clear on the original matches`, `fix(sidebar): remove only the tab that shows each related chat`, `fix(agent-mode): delete only the chat file a command identified`, `fix(mcp): delete only the file a cleanup request read for each chat`, `fix(sidebar): list both archived chats that share a tab ID`, `fix(agent-mode): say when a copy stays and clear an old refusal`, `fix(sidebar): name the archived chats that Clear refuses`, `fix(agent-mode): keep a chat command on the chats it started with`, `refactor(agent-mode): give each chat deletion its chat ID`, `fix(mcp): show the message of a deleted chat in the cleanup reply` |

Terms: an archived tab is a closed tab that keeps its chat. Clear deletes the archived chats that the list shows. A pair is two archived tabs with one tab ID and different chats, left by a merge of two copies of a workspace.

## 1. Delete only the confirmed chats

### Which chats and tabs a command takes

- Decision: a command records the chat IDs while the tabs still exist and deletes by those IDs. A chat's file keeps the ID of the tab it last used, so a lookup by tab ID also finds older chats. Source: approved plan.
- Decision: the plan of a command attaches a tab only to the chat that the sidebar shows for it. A sub-agent chat without a tab of its own goes with its nearest ancestor that has one. Archive leaves its file alone. Source: approved plan.
- Decision: the sidebar, the title bar, Cmd-W, Close Tabs to Left or Right and `close_tab` use this plan and resolve it again after the required saves. Only a sidebar row identifies a chat whose tab has no link. The other commands close such a tab and keep the older chats that name it. Source: approved plan.
- Decision: the plan is made before the command's first wait, so a workspace switch right after the command can't redirect it. Source: review finding.
- Decision: after making the plan, the command yields once. Creating a tab queues a save of the open chat, and if that save came later, the command took it for a change and refused. Source: agent judgment.
- Decision: discarding a tab that was opened to resume a saved chat keeps the chat's file. Without a recovery claim, the tab stays open too. Source: approved plan.

### Which file a command deletes

- Decision: after a workspace rename, a chat can have a file in the old and the new folder. A command records one file per chat before the first tab closes: the one this window loaded, or else the one the app would open. The other copy stays. If the recorded file is no longer the one the app would open, the deletion fails and the index entry stays. Source: approved plan.
- Decision: right before each deletion, the command looks for another tab or archived tab with the same chat. If there is one, the file stays and the chat is reported. An archived tab that only shares the tab ID doesn't count. `cleanup_sessions` checks only live sessions, because it clears the links itself. Source: approved plan, and a review finding for the shared tab ID.

### Clear and the archive

- Decision: Clear takes the chats that matched when the confirmation opened, also when the archive is collapsed or a match is on another page. It finishes the saves of the open and the archived chats before it closes the first tab. Before it empties the archive, it resolves the related chats again and stops if one has left the tree. This second check starts at the chats with a tab, so that each keeps its children without one. The warning then counts the tabs that closed. Source: approved plan, and a review finding for the order.
- Decision: loading the index keeps an entry for every chat that an archived tab links to, under that tab's name. On `main`, one chat of a pair had no entry, and its row borrowed the details of the other. Source: a check in the debug app.
- Decision: Clear refuses a pair, shows both names and says to delete them one at a time. This also holds while a search hides one of the two, or when Clear would take one along with its parent. Source: a check in the debug app and review findings.
- Decision: only a chat with a row counts as the second one of a pair. Clear leaves an archived tab alone if its chat is empty or its file is gone, unless that chat is a sub-agent chat of a listed one. The confirmation's general warning about sub-agent chats covers those. Source: review finding, orchestrator judgment for the exception.
- Decision: an archived tab without a link shows an older chat of its tab ID only if no other tab links to that chat. Before, such a tab next to a linked one blocked every Delete of the linked chat. Source: review finding.

### MCP requests

- Decision: `cleanup_sessions` keeps the sessions below a listed one unless they're in the list too, as #755 decided in [its ledger](2026-12-29-agents-control-their-own-sessions.md). It closes only the tabs of the chats it deletes. Source: request.
- Decision: `cleanup_sessions` applies its skip rules to every chat it would delete, including children. Source: request.
- Decision: `cleanup_sessions` deletes the file it read for each chat. If that file has gone by the time of the deletion, a copy in another folder stays. The result says when a copy stays, or when the app couldn't check for one, because `list_sessions` then still shows the chat. The formatted reply, which most agents read, has these messages too. Source: review findings and the check in the debug app.
- Decision: a link in the archive doesn't stop `cleanup_sessions`. The request clears the link to the chat it deleted and keeps the archived tab. Source: agent judgment, from the behavior on `main`.
- Decision: if a link opens another chat in the tab during a cleanup, that chat keeps its session and its run. A canceled request doesn't delete the chat it was waiting for. Source: review findings.
- Decision: `close_tab` checks that the tab still shows the chat it read, and a refused close is an error. Title bar Delete shows a refusal in the sidebar, and the next one that works clears it. A refusal that changed nothing gives its reason. Source: review findings.

### Refactor pass

- Decision: `removeComposeTabs` has one end part for both of its paths, and one function says which chat an archived row stands for. Clear builds its targets in one pass. Source: refactor review.
- Decision: `deleteSession` takes the chat ID from its caller and refuses at the start if the tab shows another chat. Before, it read the ID from the tab. During a workspace switch, that could have been a chat of the other workspace. Source: refactor review. I found that case by reading the code and didn't reproduce it.

### Evidence

- Evidence: the tests ran on all commits together, on top of `main` at `5240655f0` (build 90). Temporary builds had 82 switches in total, each turning off one part of the change. With every part on, all 75 selected tests passed. Each switch then made its test fail at the expected assertion. Without the switches, 326 tests passed in 24 suites. Formatting, strict lint and the RepoPrompt build passed.
- Evidence: a merged debug build of the first four commits passed 10 of 18 steps by hand. The test setup couldn't settle another 7, and the step with a pair failed. That led to the decisions about pairs. The later commits haven't run in the debug app yet.
- Limit: the tests build the archive that a merge of two workspace copies leaves behind. They don't run the merge itself.
- Limit: while the index still loads, a chat that isn't in it yet has no row, so Clear can delete the listed chat of a pair without a refusal. The other chat keeps its file.

### Deferred

- Deferred, under #734: the wording and counts of the Delete confirmations, a question before an archived row's Delete, which has none on `main` either, and refreshing the list after a refused row command.
- Deferred, under #649: taking a chat from another window before the sidebar deletes it.
- Deferred, under #779: the formatted reply of `cleanup_sessions` gives only the number of skipped sessions.
- Deferred, no issue yet: after `cleanup_sessions` deletes an archived chat, its archived tab can show an older chat that used the same tab, as on `main`. Restoring one chat of a pair and archiving it again replaces the other one's archive entry, as on `main`.
- Deferred, no issue yet: some older code could be simpler. In `cleanup_sessions`, the cancel branch for committed deletions looks unreachable, and nothing reads three fields of `CleanupSessionCandidate`. `deleteSession` and `finalizeDeletedAgentSessionReferences` tear down a session with the same steps, which could be shared.
- Deferred, optional points of the refactor review: the archive lookup could be built only when a row without a link needs it. The two tests for an archived tab without a link repeat the check of the list. `ChatDeletion` treats a missing skip rule as "count the links to the chat", which a property with a name of its own would say more clearly.
