# Run ledger: port upstream PR 1193, loading state for a restored chat

Request: distribution issues #414, #444, and #456 · Plan: `1193-restored-chat-first-paint-2026-12-25.md`

Re-implement the transcript part of upstream PR 1193 (squash commit `0e014683c`): while a saved Agent chat loads, the transcript pane shows a loading state instead of the new-chat screen, and a load that fails says so and offers Retry. Also port the part of upstream PR 1363 (squash commit `8b47b8ad1`) that refuses to save a chat whose load failed, so its file stays as it was, and the same refusal for a chat that is still loading.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Pane state, load endings, and publication | done | pair · Restored chat review; engineer · Refactor: 1193 item 1 load endings | `fix(agent-mode): tell a saved chat that is loading or failed from a new one` |
| 2. What "loaded" means, saves, and composer sends | done | pair · Saved chat persistence review; engineer · Refactor: 1193 item 2 saved-chat rule | `fix(agent-mode): never save a chat over the file it hasn't loaded` |
| 3. MCP and archiving | done | engineer · MCP and archiving for unloaded chats | `fix(agent-mode): refuse MCP calls on a chat that isn't loaded` |
| 4. New chats, workspace switches, and the view | done | engineer · New chats, workspace switches, pane view | `fix(agent-mode): load the tab on screen after a workspace switch`, `fix(agent-mode): show a loading or failed chat instead of the new-chat screen` |
| 5. Independent review and full check | done | Codex reviewer · Independent review: port 1193 restored chat | `fix(agent-mode): refuse a deep link to a chat that didn't load`, `docs(agent-mode): correct why an effort choice isn't saved` |
| 6. Outside reviews | done | none, made by the orchestrator while no agent could run | `fix(agent-mode): show an unloaded chat's own composer`, `fix(agent-mode): lock model parameters until a chat has loaded`, `fix(agent-mode): refuse a new goal while its chat loads` |
| 7. Live checks | partial | none, run by a separate tester | `docs(ledgers): record the live checks of the restored-chat port` |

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

- Decision: MCP calls that would use a chat's history refuse until the chat is loaded, with the same text the composer shows: resuming it, taking control of it, configuring it, sending it an instruction, and reading its transcript. Before, they reported success or returned an empty transcript. Upstream PR 1363 refuses at the same points. A call that first has to find the chat or take control of it waits for a load that is running, and refuses only if the chat still isn't loaded afterwards. An instruction to a chat that MCP already controls doesn't wait and is refused at once. Source: design review.
- Decision: this covers `/goal` sent over MCP during a load. It used to add a row at once, and that row made a healthy load fail. Source: condition set by a design reviewer.
- Decision: starting a run and running a native command each check again right before the work starts. No known way in reaches those two checks, so they have no test. Source: review.
- Decision: archiving a chat with edits waits for a load that is running or hasn't started, then saves. A chat that failed to load archives as it is, and its file is untouched. Source: design review.
- A refused resume can't delete the chat's file. The tab made for the resume has a new ID, and deletion matches the tab ID stored in the file. A test resumes an unreadable chat and finds the file unchanged and the tab gone.
- Evidence: with the checks disabled, six of the seven new tests fail. The seventh guards archiving a failed chat, which already worked. One more defect that review found, an archive during a Retry that dropped a rename, has a test that fails without the fix.
- Refactor: one function turns the refusal into an MCP error, one looks up a live chat for transcript reads, and one test step loads an unreadable chat.
- Declined from review: capturing every tab's chat before archiving several at once. If a link moves a chat between tabs in that moment, the tab the user picked is archived with the chat it now holds, and no file is lost. Also declined: a debug hook that tells the archive test when archiving starts to wait. The test can't fail by chance, and it fails when the wait is removed.

## 4. New chats, workspace switches, and the view

- Decision: "+" never starts a load. It creates the chat's ID itself, so the chat counts as loaded from its first moment, and its pane goes straight to the new-chat screen. Source: approved plan.
- Decision: after a workspace switch, Agent Mode loads the tab that is selected now, not the one that was selected when the switch began. Upstream PR 1193 doesn't change this. Before, the tab picked during the switch showed the new-chat screen until it was selected again. With the new loading state it would have said "Restoring conversation…" with nothing loading. Source: approved plan.
- Decision: a tab picked during a switch that is refused or cancelled loads when that switch ends. Nothing loaded it before, because Agent Mode's switch handler runs only for a switch that goes through. Source: approved plan and orchestrator judgment.
- Decision: every new selection drops a tab that was still waiting to load, and showing Agent Mode loads the tab on screen before any waiting one. A late sidebar refresh could otherwise make it load a tab that isn't selected. Source: review.
- Decision: the pane shows "Restoring conversation…" with a spinner while a chat loads, and "This saved conversation could not be loaded." with a Retry button after a failure. It never shows a path or an error description. Source: approved plan.
- Evidence: with the new-chat and switch changes reverted, two tests fail with six failures. The test for a cancelled switch fails without the code that resumes the tab, and the test for showing Agent Mode fails with the old order. With everything in place, 54 tests pass across the restoration, row, composer, and title bar suites. A throwaway check showed that an ordinary switch still loads its tab once.
- Left untested: a tab selected after the switch handler finishes but before the switch ends. The same code resumes it, but the test hook for switch phases can't reach that moment. The view has no unit test and is checked on screen.
- Refactor: selecting a tab is now the only step that clears the waiting tab, apart from the rollback of a tab whose creation failed.
- Declined from review: disabling Retry while another read of the same chat runs. That read is the retry, and the button works again if it fails. Also declined: deferring a tab picked after the switch ends but before Agent Mode discards the old workspace's chats. It costs one extra read, and the selected tab still loads.

## 5. Independent review and full check

One reviewer from another provider, which wrote none of the code, compared the branch with both upstream diffs and read it for defects.

- Fixed: a deep link to a tab whose saved chat couldn't be read reported success, and the window read the file a second time. The link is now refused, with the condition that upstream PR 1363 uses. A new test covers a link that names the chat and one that names only the tab, and it fails without the check.
- Withdrawn: a missing test for a tab selected after the switch handler finishes. The code that resumes the tab reads the same values in the cancelled-switch test, so that test covers it.
- Declined: the archive test could pass if archiving hasn't started yet. The reason is under item 3.
- Differences from upstream PR 1363 that the review found and this port keeps:
  - Three tools that an agent calls during its own run (`shareThoughts`, `waitForNextUserInstruction`, and `askUser`) don't check that the chat is loaded. A run can't start in a chat that isn't loaded, and the reviewer found no way to reach them in one.
  - Finding an agent's parent chat can link a tab to a new chat without checking that a saved one is loaded. Saves are still refused, so no file is at risk.
  - A UI test that turns saving off sees the new-chat screen, where upstream shows the failure.
- Evidence: the `pr-ready` lane passed on the branch with 2,265 root tests. `main` moved while it ran, so the branch was rebased without conflicts and the lane runs again on the final head. The pull request description records that run.
- After the rebase: the port of upstream PR 2270 had stopped saving an effort choice on a saved chat, because a save didn't check that the chat had loaded. This port adds that check, so the comment that gave the reason is corrected here. Saving the choice is part of #453 and stays out of this port.

## 6. Outside reviews

One of the reviewers, who hadn't seen the work before, said to merge the port and made two small remarks. The other asked for two fixes first.

- Fixed: a chat that was loading or couldn't be loaded kept the previous tab's attachments, agent, model, and other controls on screen. The composer and its controls now come from the selected chat, loaded or not. `testUnloadedChatShowsItsOwnComposer` checks the displayed composer. Source: review finding.
- Fixed: a model parameter chosen during a load was replaced by the saved one. The controls and their handlers are locked until the chat has loaded, as they are during a run. The other fix the reviewer offered, keeping the choice and applying it after the load, needs more state for the same result. `testModelParametersAreLockedUntilTheChatHasLoaded` covers it. Source: review finding.
- Fixed: a new `/goal` sent while its chat loads is refused outside MCP too. The composer waits for the load before it sends, so only another caller could reach this. `/compact` still waits for the load, as the port of upstream PR 1659 has it. Source: review remark.
- Fixed: the message for a chat that couldn't be loaded wraps and keeps a margin in a narrow pane, as in upstream PR 2172. Source: review remark.
- Declined: a resume over MCP can read a corrupt file twice. The resume is refused either way, and nothing is written.
- After the rebase onto the port of upstream PR 1659: that port's test for a message steered during a load expected the message to wait. This port refuses it at once, as item 3 decides, so the test now expects the refusal.
- Fixed, from a review of these changes: a load that ends after Agent Mode was left doesn't restart the polling for provider models. The test setup turns that polling off, and no test covers this.
- Known limit: while a workspace switch is running, a newly selected tab shows the previous tab's composer until the switch ends.
- After these fixes, both reviews of the branch say to merge it.

## 7. Live checks

A separate tester ran these on December 26, 2026, on a debug build of `6a59d8a3a`. Every check of the screen passed.

- Evidence: a saved chat showed the loading state and then its messages when the tester switched workspaces, left one with **Exit** and reopened it, and relaunched the app. The new-chat screen never appeared between the switch overlay and the messages. At launch, one frame showed it on the empty tab of the Default workspace, before the overlay.
- Evidence: "+" went straight to the new-chat screen. An untouched tab, a relaunch into a blank tab, and a titled chat whose file was moved away also ended there, after a short loading state.
- Evidence: a chat with a corrupt file showed the error and Retry. The file's checksum stayed the same through Retry, a rename, a message refused in the composer, and three refused MCP calls. The composer kept the message. "+" opened a new chat from there, and after the file was repaired, Retry showed the chat at its last message.
- Evidence: both panes were centered and readable in light and dark, at 14 and 18 points.
- Order of the log lines: the pane's change to `transcript` comes before the load's `applied` line, by 0.6 ms on the switch, 112 ms on the relaunch, and 156.6 ms on the reopen. The load writes its line last, and the app can publish the chat before that.
- On the reopen and the relaunch, that `transcript` line counted no rows. The window never shows an empty transcript there. `onTabChanged` clears the loading marker, which writes the line, and publishes the rows in the same call on the main thread. The window can't draw between the two. The recordings go from the loading state to the messages.
- Evidence: with a chat of 800 turns, reading its history, resuming it, and sending it an instruction over MCP each waited for the load and then used the whole chat.
- Found, outside this port: a synthetic chat of 2,800 turns took 76 seconds to load, and a history request over MCP timed out meanwhile. A build without the port took 80 seconds and lost the same request. #536 tracks porting the fix from upstream PR 2040.
- Not run: scrolling while a reply arrives in parts. Claude Haiku 5.5 delivered its replies in one jump, and Codex stopped at the approval of its hooks. The check runs on the debug build of the release candidate, with a provider that streams its replies in parts.
- Not run: the immediate refusal of an instruction to a chat that MCP already controls. The tester couldn't bring a loading chat into that state. `testMessageRefusedAfterHydrationComesBack` in `AgentRunStartupTicketTests` covers it.
