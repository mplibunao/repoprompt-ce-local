# Delete chats by ID (#734)

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Keep earlier chats of the same tab and limit Clear to the original matches | Implemented | Chat deletion, part 1 | `fix(sidebar): delete chats by ID and keep Clear on the original matches` |
| Remove only the tab that shows each related chat | Implemented | Chat deletion, part 2 | `fix(sidebar): remove only the tab that shows each related chat` |
| Delete only the file a command identified, and check Clear before each step | Implemented | Chat deletion, part 2 | `fix(agent-mode): delete only the chat file a command identified` |

## Chat files and Clear

Several saved chats can share a tab ID. Once the tab closes, the index can point back to an earlier chat. The removal plan records the chat IDs while the tabs still exist. After the required saves, cleanup records the source file for each chat. It deletes that file in the original workspace even if the user switches workspaces. Only a successful deletion removes the entry from the active workspace's index.

Clear records the chat IDs that matched the search, even when the archive is collapsed or a match is on another page. Confirmation covers those rows and their related chats. A new unrelated row stays in the archive. If either group fails the checks before closing, both groups stay. If a child leaves the tree after open tabs close, Clear keeps the archive and reports how many tabs closed.

## Related chats and their tabs

A saved chat keeps the ID of the tab it last used, even after that tab opens another chat. The removal plan used that ID, so deleting a parent could close a tab that showed an unrelated chat. The plan now attaches a tab only to the chat the sidebar shows for it. A sub-agent chat without a tab of its own is deleted with its nearest ancestor that has one. Archive leaves its file alone.

The sidebar, the title bar, Cmd-W, Close Tabs to Left or Right and `close_tab` all use this plan and resolve it again after the required saves. Only a sidebar row identifies a chat whose tab has no link. The other commands close such a tab and keep the older chats that name it.

A tab opened to resume a saved chat can be discarded before the resume finishes. Discarding it keeps the chat's file.

The command yields once before it reads the workspace. Creating a tab saves the workspace, which queues a save of the open chat. If that save came during the command's own save, the command took it for a change to the chat, and deleting a new chat with unsent text was refused.

## Which file a command deletes

After a workspace rename, a chat can have a file in the old and the new folder. A command records one file per chat before the first tab closes: the file this window loaded, or else the one the app would open. The same record covers the open tabs and the archive. The second copy stays. If the recorded file is no longer the one the app would open, the deletion fails and the index entry stays.

Right before each deletion, cleanup looks for another tab or archive entry with the same chat. If there is one, it keeps the file and reports the chat.

Clear finishes the saves of both groups before it closes the first tab. Before it empties the archive, it resolves the related chats again from the rows that matched, and stops if one has left the tree. It refuses archived chats with different IDs and the same tab ID, and asks the user to delete them one at a time.
