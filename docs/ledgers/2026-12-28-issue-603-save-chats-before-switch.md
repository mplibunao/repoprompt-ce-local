# Save chats before a workspace switch

Fixes #603

| Item | Outcome | Commit |
| --- | --- | --- |
| Write unsaved chats when a workspace switch or a window close drops their sessions | done | `fix(agent-mode): save chats that a workspace switch drops` |

**Decision I started from:** when a session is dropped, its chat is copied and the copy is written in the background. Only a load of the same chat waits for that write. Each session remembers its workspace. Closing a window waits for its writes without a time limit.

## What I found

`scheduleSave` waits one second and starts over with every change. `handleWorkspaceSwitch` cancelled the runs and dropped the sessions, and the delayed save then couldn't find the session. `prepareSessionForWindowClose` had the same gap.

A save also wrote to the active workspace. When Agent Mode handles a switch, the new workspace is already active.

My first version saved the chats before dropping them and waited two seconds at most. A review found four faults in it:

- A write that took longer could land after the chat was open again without the message. The open chat then saved its older state over it.
- If another save was already running, the wait could end before the message was written at all.
- It looked for the workspace by tab ID, and two workspaces can have a tab with the same ID.
- During the wait, the app still accepted a second switch or a new message for sessions that it was about to drop.

I removed the wait, which removes the first two faults and the last one.

A review of the second version confirmed all four fixes and found three more gaps:

- A new session took its chat from the first workspace in the list that has its tab ID. If the workspace I open has a tab with the same ID, that tab showed the other workspace's chat, and showed it empty. A save could then write that chat into the wrong workspace.
- Streamed reply text waits up to a quarter of a second before it joins the chat. Both teardowns cleared that buffer before the copy was taken, so the end of the reply was missing.
- A session created before any workspace was active doesn't remember one, and a release build could never have saved it.

## What I decided

- **The copy is taken in the step that empties `sessions`,** after the last teardown. That teardown takes unsent Codex messages back out of the chat, and nothing can change a session between the copy and the drop. `makeChatToSave` builds what a save writes without suspending, and the ordinary save uses it too.
- **Writes of one chat stay in order.** The write of a copy waits for a save that's still running and for an earlier copy of the same chat.
- **A load waits for the write of its own chat,** and so do a rename of a chat that isn't open and a deletion by tab. A deletion by chat ID doesn't have to, because the data service refuses a write after it.
- **A session remembers the workspace with its tab.** It's the active workspace if that one has the tab. Otherwise it's the one that has it, because the editor can store text for a tab of the workspace I just left, and that creates a new session for it. Finding, loading, saving, naming and linking the chat use this workspace. A session that doesn't remember one looks it up by its tab each time. The sidebar's index only takes chats of the active workspace. If the chat's workspace is gone, the save fails and goes to the log.
- **Buffered reply text joins the chat before the teardown.** Codex runs and all other runs each use the function that already does this while a reply streams.
- **A tab can't move to another workspace while its session lives.** The app has no such command, and cleaning up duplicate workspaces switches their windows to another workspace first. If a tab did move, its chat would still be saved to the workspace where the session was created.

## Known limits

- Only the window that dropped a chat waits for its write. Another window on the same workspace can read the older file if it opens the chat in that moment.
- After I come back, the sidebar can show the old time of a chat that was still being written until the chat is opened or the list is refreshed.

## Evidence

The tests are in `AgentTranscriptRestorationBindingTests`. They use a real window and the chat's file on disk, and every wait has a limit.

| Test | Before the change | With my first version | Now |
| --- | --- | --- | --- |
| `testSwitchingWorkspacesSavesAMessageSentJustBefore`, also with the same tab ID in both workspaces | fails | fails for the same tab ID | passes |
| `testComingBackAfterASwitchWaitsForTheChatsWrite` | fails | fails | passes |
| `testSwitchingDuringASaveWritesTheNewerMessageLast` | fails | fails | passes |
| `testChatOfTheWorkspaceThatWasLeftIsLoadedFromThere` | fails | fails, and the chat's file is empty | passes |
| `testClosingTheWindowSavesAMessageSentJustBefore` | fails | passes | passes |

After the second review I extended two of them. The switch test now has a different chat in the other workspace's tab, and reply text that's still buffered, once in a Codex chat and once in a Claude Code chat. The window-close test has buffered reply text, too, and a session that doesn't remember its workspace. With the second version, these cases fail.

All 506 tests of the related suites passed, along with formatting, lint and the product build. In these tests the run is a simulated one without a provider. The debug app hasn't been checked yet.
