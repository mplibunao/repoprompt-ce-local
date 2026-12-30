# Delete chats by ID (#734)

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Keep earlier chats of the same tab and limit Clear to the original matches | Implemented | Chat deletion, part 1 | `fix(sidebar): delete chats by ID and keep Clear on the original matches` |
| Remove only the tab that shows each related chat | Implemented | Chat deletion, part 2 | `fix(sidebar): remove only the tab that shows each related chat` |

## Chat files and Clear

Several saved chats can share a tab ID. Once the tab closes, the index can point back to an earlier chat. The removal check in `AgentModeViewModel` now returns each tab's chat ID while the tab still exists. `PromptViewModel` passes those IDs to cleanup, including when the active workspace changes. Cleanup deletes each confirmed chat from disk and removes only its entry from the active workspace's index.

Clear records the matching archived rows and their related chats when the confirmation opens. The archive header includes matches beyond the current page. When the archive is collapsed, the sidebar looks up their chat IDs on Clear. A new unrelated row stays in the archive. A change to a targeted chat or its related tabs stops the command and refreshes the list.

## Related chats and their tabs

A saved chat keeps the ID of the tab it last used, even after that tab opens another chat. The removal plan used that ID, so deleting a parent could close a tab that showed an unrelated chat. The plan now attaches a tab only to the chat the sidebar shows for it. A sub-agent chat without a tab of its own is deleted with its nearest ancestor that has one. Archive leaves its file alone.

The sidebar, the title bar, Cmd-W, Close Tabs to Left or Right and `close_tab` all use this plan and resolve it again after the required saves. Only a sidebar row identifies a chat whose tab has no link. The other commands close such a tab and keep the older chats that name it.

A tab opened to resume a saved chat can be discarded before the resume finishes. Discarding it keeps the chat's file.

The command yields once before it reads the workspace. Creating a tab saves the workspace, which queues a save of the open chat. If that save came during the command's own save, the command took it for a change to the chat, and deleting a new chat with unsent text was refused.
