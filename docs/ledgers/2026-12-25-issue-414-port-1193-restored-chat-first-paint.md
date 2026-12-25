# Run ledger: port upstream PR 1193, loading state for a restored chat

Request: distribution issues #414, #444, and #456 · Plan: `1193-restored-chat-first-paint-2026-12-25.md`

Re-implement the transcript part of upstream PR 1193 (squash commit `0e014683c`): while a saved Agent chat loads, the transcript pane shows a loading state instead of the new-chat screen, and a load that fails says so and offers Retry. Also port the part of upstream PR 1363 (squash commit `8b47b8ad1`) that refuses to save a chat whose load failed, so its file stays as it was, and the same refusal for a chat that is still loading.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Pane state, load endings, and publication | done | pair · Restored chat review; engineer · Refactor: 1193 item 1 load endings | `fix(agent-mode): tell a saved chat that is loading or failed from a new one` |
| 2. What "loaded" means, saves, and composer sends | done | pair · Saved chat persistence review; engineer · Refactor: 1193 item 2 saved-chat rule | `fix(agent-mode): never save a chat over the file it hasn't loaded` |
| 3. MCP and archiving | done | engineer · MCP and archiving for unloaded chats | `fix(agent-mode): refuse MCP calls on a chat that isn't loaded` |
| 4. New chats, workspace switches, and the view | pending | | |
| 5. Independent review and full check | pending | | |
| 6. Live checks | pending | | |

## 1. Pane state, load endings, and publication

- Decision: a chat with no saved file shows the new-chat screen, and upstream's "could not be found" state is left out. Of 295 linked tabs in the owner's workspaces, 17 have no file. A link alone proves nothing, because "+", a chat created over MCP, and an agent run that links its parent tab all create one before anything is saved. The session index is rebuilt from the files on disk, and the saved MCP run records cover only MCP runs, so nothing tells a lost chat from one that was never saved. Source: coordinator's rule that the state needs positive evidence, and a check of the saved data.
- Decision: a failed load is recorded as the link that failed, and it stays recorded until the tab gets a new link or a load succeeds. Clear Chat, new rows, and another load attempt leave it in place, because the saved file is still unread. Source: orchestrator judgment, for #444, and a design review for the load attempt.
- Decision: a load that finds a file but can't apply it counts as failed, even when the chat gained rows meanwhile. The old code had a branch that kept those rows and called the chat loaded, so the next save would have replaced the saved chat with them. Nothing could reach that branch, and this change deletes it. Source: orchestrator judgment, for #444.
- Decision: the pane reports a failed load even when the chat has rows, because the rows would hide the reason and the Retry button. Source: orchestrator judgment.
- Decision: every load ends in a state the user can act on, including one that a refused deep link interrupts. This is the counterpart of upstream PR 1891, the fix for a loading state that never ended in upstream PR 1193. Source: approved plan.
- Decision: "+" opens a new chat while the current one shows that it couldn't be loaded. Upstream PR 1193 doesn't change this. Source: approved plan.
- Evidence: the five tests of `AgentTranscriptRestorationBindingTests` fail with the old rule for choosing the pane and pass with this change. A throwaway test showed that a message added after a failed load replaced a 7-byte unreadable file with a 1,503-byte one. A model change alone didn't, because it doesn't mark the chat as changed.
- Refactor: two identical load checks now share one function, and the tests share one wait helper. The review also suggested skipping the call that applies a tab's settings before its load. Declined, because the composer takes the tab's agent and model from that call.
- Left untested: a canceled load that ends late must not clear the task of the load that replaced it. Nothing starts a second load on such a tab today, so a test couldn't tell broken from fixed.

## 2. What "loaded" means, saves, and composer sends

- Decision: the session's loaded flag now means one thing: the session holds its saved chat, or has none. Linking a tab to a chat resets it, unless the chat was just created, and a read error no longer sets it. Before, a tab without a link counted as loaded, so linking it to a saved chat let an empty session replace the file. Source: a blocker that two design reviews raised, and upstream PR 1363, which resets the same fact on every new link.
- Decision: a save is refused until the chat is loaded. This covers a failed load (#444), an edit made during a load, and a failed image attach that discards a load (#456). The chat stays marked as changed, and the end of a successful load saves it. Source: coordinator, for #444 and #456.
- Upstream's condition, in upstream PR 1363 and still in upstream `main` at `9e23fd6c7`: a save needs a restored chat, or a new one whose configuration was saved. This port's condition: the chat is loaded, or the tab has no link. They refuse the same loads. They differ in what a refusal does: upstream reports a failed save, which also blocks closing the tab, and this port counts the save as not needed.
- Upstream PRs 2041 and 2170 didn't relax that refusal. They added a separate way to remove a tab whose file is missing, without deleting files.
- Decision: a rename no longer links a tab to a chat that the sidebar index only guesses at. It renames the tab and that chat's file. Source: design review.
- Decision: a load keeps an Auto Edit switch that the user made while it ran. Source: design review.
- Decision: a file lookup that fails for any reason except a missing file counts as a failed load, not as a new chat. Source: review.
- Decision: a message sent in a chat that couldn't be loaded is refused before anything else happens, such as creating a worktree, and its text stays in the composer. Source: #444 and design review.
- Left out of upstream PR 1363: its readiness type with five states, tracking of half-created chats and "Retry Saving", checks on worktree merges, session links, and provider reconnects, the missing-file failure, the recovery banner, and everything about overseers.
- Left out, with their own issues: an attachment added right after a workspace switch disappears (#459), archiving a tab drops its unsent message (#460), and an unreadable archived chat isn't listed (#461). The save rule does cover the moment that #459 describes: a test edits a chat before its load starts, and the file is unchanged.
- Evidence: with the fixes reverted, the six new or extended tests failed. With them, 161 tests pass across the restoration, composer, admission, MCP resume, and worktree suites. Throwaway tests showed that a refused move between tabs gives the first tab its messages back.
- Declined from review: scheduling the save after a migrating load once instead of twice. The second call only replaces the pending timer.

## 3. MCP and archiving

- Decision: MCP calls that would use a chat's history refuse until the chat is loaded, with the same text the composer shows: resuming it, taking control of it, configuring it, sending it an instruction, and reading its transcript. Before, they reported success or returned an empty transcript. Upstream PR 1363 refuses at the same points. Source: design review.
- Decision: this covers `/goal` sent over MCP during a load. It used to add a row at once, and that row made a healthy load fail. Source: condition set by a design reviewer.
- Decision: starting a run and running a native command each check again right before the work starts. No known way in reaches those two checks, so they have no test. Source: review.
- Decision: archiving a chat with edits waits for a load that is running or hasn't started, then saves. A chat that failed to load archives as it is, and its file is untouched. Source: design review.
- A refused resume can't delete the chat's file. The tab made for the resume has a new ID, and deletion matches the tab ID stored in the file. A test resumes an unreadable chat and finds the file unchanged and the tab gone.
- Evidence: with the checks disabled, six of the seven new tests fail. The seventh guards archiving a failed chat, which already worked. One more defect that review found, an archive during a Retry that dropped a rename, has a test that fails without the fix.
- Refactor: one function turns the refusal into an MCP error, one looks up a live chat for transcript reads, and one test step loads an unreadable chat.
- Declined from review: capturing every tab's chat before archiving several at once. If a link moves a chat between tabs in that moment, the tab the user picked is archived with the chat it now holds, and no file is lost. Also declined: a debug hook that tells the archive test when archiving starts to wait. The test can't fail by chance, and it fails when the wait is removed.
