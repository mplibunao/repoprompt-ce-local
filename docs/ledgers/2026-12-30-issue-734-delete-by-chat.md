# Delete chats by ID (#734)

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Keep earlier chats of the same tab and limit Clear to the original matches | Implemented | Chat deletion, part 1 | `fix(sidebar): delete chats by ID and keep Clear on the original matches` |
| Remove only the tab that shows each related chat | Implemented | Chat deletion, part 2 | `fix(sidebar): remove only the tab that shows each related chat` |
| Delete only the file a command identified, and check Clear before each step | Implemented | Chat deletion, part 2 | `fix(agent-mode): delete only the chat file a command identified` |
| Delete only the file a cleanup request read, and report refused closes | Implemented | Chat deletion, part 2 | `fix(mcp): delete only the file a cleanup request read for each chat` |
| List both archived chats that share a tab ID | Implemented | Chat deletion, after the debug app round | `fix(sidebar): list both archived chats that share a tab ID` |
| Say when a copy stays, and clear an old refusal | Implemented | Chat deletion, after the debug app round | `fix(agent-mode): say when a copy stays and clear an old refusal` |
| Show which archived chats Clear refuses, and count only listed ones | Implemented | Chat deletion, after the second reading | `fix(sidebar): name the archived chats that Clear refuses` |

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

## Archived tabs that share an ID

Merging two copies of a workspace can leave two archived tabs with one ID and different chats. Loading the sidebar's index kept one chat per tab ID, so the other chat had no entry. On `main` its row borrows the details of the first chat. An earlier commit of this change stopped lending details between chats, which hid the row. In the debug app, Clear then deleted the listed chat of the two and didn't mention the other.

- Decision: loading the index keeps an entry for every chat that an archived tab links to, under that tab's name. Both rows are listed. A deletion doesn't reload the index. The second chat has its own entry, which keeps its row in the list. Source: request for the two rows, agent judgment for the index.
- Decision: Clear also stops if a search hides one of the two. The sidebar shows both names and says to delete them one at a time. Source: request, and a review finding for the names.
- Decision: only a chat with a row in the archive counts as the second chat. An empty one, or one whose file is gone, has no row. Clear then deletes the listed chat. It leaves the other tab and an empty chat's file alone, as it does with every archived tab without a row. Source: review finding.

## MCP requests

- Decision: `cleanup_sessions` keeps the sessions below a listed one unless they're in the list too, as #755 decided. It closes only the tabs of the chats it deletes. Source: request.
- Decision: `cleanup_sessions` applies its skip rules to every chat it would delete, including children. Source: request.
- Decision: `cleanup_sessions` deletes the file it read for each chat. If that file has gone, a copy in another folder stays and the result reports the chat. Source: review finding.
- Decision: a link to the chat, such as one in the archive, doesn't stop `cleanup_sessions`, because the request clears the links to the chats it deletes. Source: agent judgment, from the behavior on `main`.
- Decision: `close_tab` checks that the tab still shows the chat it read, and a refused close is an error. Title bar Delete shows the refusal in the sidebar. If the tab can't close after its chat's file is gone, the cleanup result is `partial` and says that the file was deleted. Source: review finding.
- Decision: `cleanup_sessions` says in its result when a copy of a deleted chat stays in another folder, because `list_sessions` then shows the chat again. Source: request.
- Decision: a title bar Delete that works clears the warning of an earlier one that was refused. The commands in the sidebar do that already. Source: request.

## Evidence

The tests ran on all seven commits together, on top of `main` at `5240655f0` (build 90). A temporary build had 57 switches, each turning off one part of the change. With every part on, all 66 selected tests passed. Each switch then made its test fail at the expected assertion. The runs cover these groups:

- Chat IDs: deleting by tab ID took the earlier chat of the same tab too. Looking the chat up after its tab had closed left the confirmed file in place.
- Tabs: attaching a tab to an older chat closed a tab with an unrelated chat, also for Cmd-W and title bar Delete. Closing a tab without a link deleted an older chat's file.
- Files: without the recorded file, the copy in the other folder disappeared. Without the check for another link, a reopened chat lost its file.
- Clear: reading the archive again on confirmation deleted a later arrival, and reading one page missed a match. Without the first set of saves, an open sub-agent chat was removed although saving the archived parent failed. Without the second check, Clear deleted a chat that had left the tree. A collapsed archive offered a chat that had never matched the search. Without its own index entry, one of two archived chats that share a tab ID was hidden. Clear then deleted the listed one. When Clear counted a chat without a row, it refused the whole archive.
- MCP: a request deleted both copies of a parent and its child, and a copy it hadn't read. It refused a chat because the archive had a link to it, and skipped one that its tab hadn't loaded. `close_tab` closed a tab whose chat had changed, and reported success after a refusal.
- Queue: without the yield, deleting a new chat with unsent text was refused.

On the code without switches, 296 tests passed in 23 suites, among them the one from #755 that keeps an unlisted child. Formatting, strict lint and the RepoPrompt build passed. The first six commits type-check on their own.

A merged debug build of the first four commits passed 10 of 18 steps by hand. The test setup couldn't settle another 7, and the step with two archived chats of one tab failed. The last three commits haven't run in the debug app yet.
