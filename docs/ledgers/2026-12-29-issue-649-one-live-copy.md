# A chat is open in only one window at a time

Fixes #649 and #668. Builds on [#460](2026-12-27-issue-460-keep-unsent-messages.md) and [#603](2026-12-28-issue-603-save-chats-before-switch.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| Share the running writes of chats between windows | done | `refactor(agent-mode): track the writes of saved chats for all windows` |
| Read a chat only after its running writes | done | `fix(agent-mode): wait for running saves before reading a chat` |
| Remember what the message box had stored | done | `fix(agent-mode): keep text typed while a chat loads` |
| One live copy of a chat | done | `fix(agent-mode): open a chat in only one window at a time` |
| Say why a chat can't be stashed (#668) | done | `fix(agent-mode): say why a chat can't be stashed` |
| Stash a chat although the app saved it meanwhile (#668) | done | `fix(agent-mode): stash a chat although the app saved it meanwhile` |
| Keep an agent's child after another window took its chat | done | `fix(mcp): keep an agent's child after another window took its chat` |
| Close, archive and delete a tab only after taking its chats | next pull request | |
| `agent_run` poll, wait and cancel for a run in another window | later pull request | |

Each window loaded a chat once and then wrote everything it had with every save. A window that had missed a turn erased it that way.

## Decisions

- **Only one window has a chat loaded. The others show where it is.** I first built a version that kept a copy in every window and merged them. The reviews of the design and of the code kept finding new cases, most of them because two copies had to stay in step. With one copy, nothing has to. That version didn't land.
- **A window takes a chat without asking if the other one neither shows nor runs it.** Otherwise every chat last used in one window would need a click in the other one. The next message starts a little slower, because the idle Claude or Codex process ends.
- **`agent_run` takes an idle chat even while the other window shows it.** Otherwise a look at a finished child agent in a second window would break the next message of its parent agent.
- **The window without the chat doesn't show its rows.** It has one line of text and buttons. A transcript that follows the other window can be added later.
- **The window that has the chat lets go of it in a fixed order.** It checks that nothing runs, saves, ends the process, saves what changed since, and only then drops the chat. If one of the saves fails, it keeps the chat. The other window reads the file, so nothing else passes between the windows.
- **From the check on, every start is refused.** The check and the mark happen in one step, so a start and a take can't both succeed.
- **A window that waits for a chat takes it when the other one has stopped using it:** its run or its worktree change has ended, the chat is no longer on screen there, or the window is gone. It doesn't take it back from an agent that has only just taken it and still has to start its run.
- **If the window that takes a chat closes or switches its workspace before it has it, the other one loads it again.** Otherwise no window would have the chat, and the other one would say that it's open elsewhere.
- **Continue Here stays while Claude has background work.** The text says to stop the work or to wait, and the button is what works after that.
- **Reading doesn't take a chat.** File tools, the Oracle and `agent_manage` read the worktree and the transcript from the window that has the chat.
- **Letting go keeps the chat's worktree loaded in that window.** Each window loads worktrees for itself. Releasing it would mean a new scan each time the chat comes back. Closing the window releases it.
- **The result of a finished run is kept when another window takes the chat,** so an agent that waits for it still gets it.
- **An agent's child stays its child when another window takes the chat.** The window that let the chat go remembers the parent and that the child was an Explore agent. Everything else comes from the chat's saved entry or its file, because that window has nothing else of the chat.
- **A stash goes on after another save only because one window has the chat.** Its last write comes after the tab has moved to the archive. With a copy in a second window, that write could replace newer text from there.

- **Only the window that has a chat can save it.** A closing window still has the loaded chat for a while, and a save that was running can ask for another one. That one would replace what the next window has saved since.
- **A move and the close of a window share one shutdown.** A second shutdown of the same Claude process would lose the conversation's ID.
- **Only the window that has a chat can change its worktrees or decide about its title.** A new agent that inherits the worktrees reads them there.
- **A link doesn't replace a waiting chat while its message box has text.** That text can't be saved with its own chat, and would end up in the other one.
- **If the last save of a stash fails, the tab comes back.** The archive would otherwise list what the file doesn't have. The same happens when a running reply adds something during each of three saves. The chat comes back without its run, because the archive has already removed the MCP connection between the run and the tab by then. A new run brings its own connection. Rarer cases are listed under Known and left.

## Review

Astra and DeepSeek reviewed the first version, the design of this one, and the first two pull requests. Fixed in those two after the reviews:

- A read waited for only one of several writes.
- Two more reads of `agent_manage` didn't wait at all.
- An older workspace switch could close chats of the newer one.
- A switch or a window close canceled a running Retry.

They also reviewed the change for #668 while it was one commit. Fixed after that:

- The archive didn't list a new chat that had changed during its save.
- The last write of a stash left out a reply that was still buffered.

DeepSeek reviewed all three commits of this pull request. Fixed after that:

- The last save of a chat that moves wasn't checked, so a failure lost what was typed during the move.
- A chat could end in no window if the window that took it closed.
- A title from `set_status` didn't reach the file if another window had the chat.

Astra reviewed the three commits after that. Fixed:

- A window that was closing could save its older copy after the next window had saved a new turn.
- A move and a window close could end the same Claude process twice.
- A link could take unsent text of a waiting chat along into another chat.
- `get_log` could return another chat's transcript if a link opened that chat during the read.
- `set_status` reported a title as applied that the other window had refused.
- `manage_worktree` reported a change that the chat didn't get.
- `agent_run` start failed if the chat it inherits worktrees from was open in another window.
- A waiting window didn't notice that the other one had stopped showing the chat or had finished a worktree change.
- A stash whose last save failed dropped the chat.
- After a failed last save during a move, a waiting `agent_run` no longer saw the state of the chat.

Astra then read these fixes. Fixed after that:

- If a chat was restored from the archive during the last save of its stash, the stash ended the chat's new run.
- A stash of a running chat went on saving for as long as text came in.
- A link that was opened again after its warning took the workflow of the waiting chat along.

DeepSeek and Astra read that version. Fixed:

- A chat that came back after a failed stash still had its run, but without the MCP connection to the tab.
- If the archived tab was deleted during the failed save, the chat stayed loaded without a tab, and the window said that it was still open.

Opus and DeepSeek read the three commits on top of the change that lets agents control only their own sessions. Fixed after that, in a fourth commit:

- After another window had taken a finished child's chat, `agent_explore` refused the child's own parent agent, and `cleanup_sessions` skipped the child as not started by MCP.
- `cleanup_sessions` would have deleted such a chat without its Codex conversation. I found this one while I fixed the others.

Known and left:

- If a second window selects a new chat while the first one is still creating it, both can say that it's open elsewhere. The timing is narrow, and **Continue Here** in the second window gets the chat.
- **Show That Window** takes the chat if the app can't find the other window or the chat's workspace.
- If the first message of a new chat fails because its worktree can't be created, a waiting window can go on saying that the chat is running until the chat is selected again.
- If a chat is restored from the archive while its stash still saves it, a run that was already going has lost its MCP connection to the tab.
- If the last save of a stash fails after the tab has moved to the archive, an MCP client outside the app that was bound to the tab has to bind again when the tab comes back. If the app refuses the stash before that, the client stays bound.
- If the last save of a stash fails and the tab can't come back, the chat's MCP control and its Claude or Codex coordinator are torn down twice. The second time finds nothing left to end, and the process is shut down once.
- The write that follows the last save of a stash isn't awaited. It only has something to write if a message was given back in that moment. Every load and every later write of the chat waits for it, but a failure is only logged.
- If an agent reads a chat in the moment in which another window loads it, the reading window can take it.
- If a link opens a second chat in a tab whose chat is moving, the window can drop the second chat too and say that it's open elsewhere.
- After a chat has moved, `agent_run` poll in the first window can show the state of a newer run in the second one.
- After a finished chat has moved, `agent_run` cancel in the first window says that the handle has expired. Nothing was running, and wait and poll still return the result. I tried a more exact answer and took it out again, because it also changed the answer for a session without a live handle, and `testAgentCancelWithoutALiveHandleStopsNothing` failed.

## Evidence

The tests are in `AgentTranscriptRestorationBindingTests`. They use real windows and the chat's file on disk, and call the app's code directly. No test clicks a button or starts Claude or Codex. Where a process matters, a stand-in for Claude's records when it ends. I ran them on December 29 and 30, without the fix and with it. For the first row, "without" is the code before this change. For the others, I turned off only the line that the test protects. `testATakeWaitsForTheCloseOfTheOtherWindow` gives the second window 100 ms to load the chat too early, so on a very slow machine it could pass without the fix. At its end, `testAChatStaysOpenIfTheArchiveCannotSaveAllOfIt` simulates the next run with a connection that it binds itself. It shows that `set_status` and `ask_user` reach the tab that came back. It doesn't show that a real run starts there: the question would appear even if Claude failed to reconnect. It would also pass if the chat's MCP state weren't observed again.

| Test | Without the fix | Now |
| --- | --- | --- |
| `testAWindowWithoutTheChatNeverReplacesAnotherWindowsTurn`, for a save, a stash, a workspace switch and a window close | fails each time: the other window's message is gone from the file | passes |
| `testAWorkspaceSaveDuringATakeDoesNotKeepTheChat` | fails: the second window doesn't get the chat | passes |
| `testAChatThatCannotBeSavedStaysInItsWindow`, when only the save after the process has ended fails | fails: the first window drops the chat, although the file doesn't have the typed text | passes |
| the same test, without setting up the MCP observer again | fails: a waiting `agent_run` never gets the question | passes |
| `testAWindowGetsItsChatBackWhenTheOtherOneEndsDuringTheTake`, for a close and a workspace switch | fails: the first window never gets the chat back | passes |
| `testAQueuedCodexMessageGoesAlongAsUnsentText` | fails: the second window doesn't get the chat | passes |
| `testReadingAChatLeavesItInItsWindow`, for a title from `set_status` | fails: the file keeps the old name | passes |
| `testStashingFromTheWindowShowsWhyItIsRefused` | fails: no message | passes |
| `testArchivingGoesOnWhenTheAppSavesOrConfiguresTheChatsMeanwhile` | fails: the stash is refused | passes |
| `testArchivingARunningChatKeepsTheBufferedReply` | fails: the reply isn't in the file | passes |
| `testArchiveListsANewChatThatChangedDuringItsSave` | fails: the list has the older setting | passes |
| `testAWindowThatHasLetGoNeverSavesTheChatAgain` | fails: the second window's turn is gone from the file | passes |
| `testATakeWaitsForTheCloseOfTheOtherWindow` | fails: the second window loads the chat before the process has ended | passes |
| `testAWaitingWindowGetsAChatThatIsNoLongerInUse`, for another tab, Agent Mode closed and a worktree change | fails each time: the second window never gets the chat | passes |
| `testReadingAChatNeverReturnsAnotherChatOfItsTab` | fails: the reader gets the other chat | passes |
| `testALinkNeverTakesUnsentTextOfAWaitingChatAlong` | fails: the link opens the other chat, and the text is gone | passes |
| the same test, without resetting the workflow | fails: the other chat has the workflow of the waiting one | passes |
| `testReadingAChatLeavesItInItsWindow`, for a title that the other window refuses | fails: the title is reported as applied | passes |
| `testWorktreesOfAChatThatAnotherWindowHas`, for an unbind | fails: it reports success | passes |
| the same test, for a new agent that inherits the worktree | fails: the start is refused | passes |
| `testAChatStaysOpenIfTheArchiveCannotSaveAllOfIt`, without checking the last save | fails: the chat is archived without the end of the reply | passes |
| the same test, without the limit of three saves | fails: the app goes on saving while the reply goes on | passes |
| the same test, without ending the run | fails: the run goes on in the tab that comes back | passes |
| `testAChatDeletedDuringTheArchivesFailedSaveIsDropped` | fails: the message says that the chat is still open | passes |
| `testAChatRestoredDuringTheArchivesLastSaveKeepsItsRun` | fails: the stash stops the new run | passes |
| `testAnAgentGetsTheResultOfItsExploreAgentAfterAMove`, without keeping the parent | fails: the chat "is not an explore child of the current agent session" | passes |
| the same test, without keeping that it was an Explore agent | fails with the same error | passes |
| `testAnAgentStillListsItsChildAfterAMove` | fails: the child is listed as idle, not as completed | passes |
| `testAnAgentCleansUpItsMovedChildOnceNoWindowHasIt`, without reading the file | fails: the child is skipped as `not_mcp_originated`, also when no window has the chat | passes |
| the same test, without the cleanup of the Codex conversation | fails: the conversation isn't cleaned up | passes |

I ran the other new tests only with the change. The last five rows ran on the final code, the others before the fourth commit. In the last row, a stand-in for Codex reports which conversation it was asked to clean up.

On December 30 I ran all 63 related suites in one run on the four commits, on top of the change that lets agents control only their own sessions. All 1,295 tests passed, along with lint and the app build. The two runs before it had failures. In the first, `testAChatThatCannotBeSavedStaysInItsWindow` and `testReadingAChatNeverReturnsAnotherChatOfItsTab` had mistakes in their own setup, which I corrected. In the second, `testAgentCancelWithoutALiveHandleStopsNothing` failed because of the answer that I then took out.

I haven't run this in the debug app yet.
