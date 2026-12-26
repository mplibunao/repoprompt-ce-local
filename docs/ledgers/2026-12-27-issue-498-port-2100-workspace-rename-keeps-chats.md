# Keep chats after a workspace rename

I'm porting upstream PR 2100 for #498. A rename changes the display name but can leave chats in two folders with the same workspace ID.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Find the folders and protect cleanup | done | Guard duplicate cleanup when a workspace has chats in another folder |
| 2. Restore and save Agent chats | pending | |

## 1. Find the folders and protect cleanup

I followed the approved plan and counted each directory once. If one document matches the workspace ID, new chats go beside it. With no document I prefer an existing current-name folder, then the first match by path. With several documents I use the current name. Custom storage stays in its own directory.

For the same chat ID I prefer a sibling over the document folder so edits survive a rename back. Among siblings I prefer the current name, then path order. I keep both files and log differing copies once. Cleanup can copy only one folder per workspace, so I skip it if either side has sibling chats or the scan fails.

In a temporary fixture on `9f664074d`, cleanup retired a duplicate with sibling history. I reran `WorkspaceDuplicateCleanupTests` and `WorkspaceSessionHistoryTests` with the guard. Both passed, including the case-only rename and rollback after a failed Chat copy.

I left the workspace save changes from #544 alone. I'll handle Oracle history separately under #498 because #546 changed how it counts conversations.
