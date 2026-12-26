# Keep chats after a workspace rename

I'm porting upstream PR 2100 for #498. A rename changes the display name but can leave chats in two folders with the same workspace ID.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Find the folders and protect cleanup | done | Guard duplicate cleanup when a workspace has chats in another folder |
| 2. Restore and save Agent chats | done | Restore Agent chats after a workspace rename and save edits in place |
| Agent history listings | done | Keep readable Agent chats in the list when a folder scan fails |
| Lookup by tab ID | done | Reject incomplete folder scans when looking up an Agent chat by tab |

## 1. Find the folders and protect cleanup

I followed the approved plan and counted each directory once. If one document matches the workspace ID, new chats go beside it. With no document I prefer an existing current-name folder, then the first match by path. With several documents I use the current name. Custom storage stays in its own directory.

For the same chat ID I prefer a sibling over the document folder so I can still see edits after renaming back. Among siblings I prefer the current name, then path order. I keep both files and log differing copies once. Cleanup can copy only one folder per workspace, so I skip it if either side has sibling chats or the scan fails.

On `9f664074d`, `testCleanupPreservesBothWorkspacesWhenEitherHasSiblingHistory` failed because cleanup retired a duplicate with sibling chats and the group count fell from one to zero.

When I gave the document folder priority, `testDuplicateSelectionSurvivesRenameBack` failed because the lookup chose the older copy and logged the wrong folder.

I reran `WorkspaceDuplicateCleanupTests` and `WorkspaceSessionHistoryTests` with the guard. Both passed, including the case-only rename and rollback after a failed Chat copy.

I left the workspace save changes from #544 alone. I'll handle Oracle history separately under #498 because #546 changed how it counts conversations.

## 2. Restore and save Agent chats

I kept the source file on each tab. A second window can reopen another copy after a deletion. A late save or deletion from the first window must leave that copy alone. I check ownership again after pending writes finish. Only the file's own index changes on save or removal.

I kept the load and retry checks from #414. A failed lookup for one tab leaves other readable chats in the sidebar. Only a confirmed absence allows a fresh chat. I removed the save on transcript repair and kept the newer save for an Auto Edit change made during loading.

On `2d6548d1b`, `testRenameKeepsAgentEditsBesideTheOriginalDocument` failed because reading created a second folder, missed the earlier chat and listed only the new one.

I ran 90 focused tests for the first two commits. All passed. The temporary workspaces covered two windows, an edit during the first save, a switch after rename, a stale index, a change of owner during a write and a retry from a sibling folder.

I reran these tests in temporary workspaces. Each failed when I switched off the corresponding protection.

- In `testFirstSaveKeepsItsSourceAcrossAnEditButNotAcrossARebind`, omitting the tab's source gave the second save `nil` instead of the URL the first save returned.
- In `testOwnerChangeWhileWritingLeavesTheReplacementAlone`, checking ownership before queuing the write let the writer overwrite a replacement file from another workspace.
- In `testTwoWindowsKeepSeparateSourcesAfterDeletingTheShownCopy`, deleting by chat ID alone let the first window delete the copy the second window had reopened.
- In `testBoundChatMissingFromIndexRestoresWithoutRewritingLegacyData`, I restored the automatic save on load. Opening the chat missing from the index changed its file from 1,248 to 1,287 bytes.

## Agent history listings

I reproduced both failures in temporary folders before changing how the listing works.

- `testListingReportsWrongWorkspaceDocumentOnceAndKeepsReadableChats` returned the valid chat but logged nothing when the other folder's document belonged to another workspace.
- `testRecentSessionsKeepsSelectedFilesWhenIndexScanFails` threw a permission error when the index rebuild couldn't list a folder again, even though I could read the chosen file by name.

I now report an incomplete lookup once per listing. If a folder's index scan fails, I read headers from the files I selected for that folder. Both `recentSessions` and `listAgentSessionsMeta` use the same selection before sorting and applying the limit. All 92 focused tests passed.

## Lookup by tab ID

On `3e1743f65`, `testTabLookupThrowsAndReportsOnceWhenItsOnlyFolderCannotBeListed` failed because the lookup returned `nil` and logged twice when it couldn't list the only folder.

I applied #414's rule that only a confirmed absence means the tab has no saved chat. `findAgentSessionForTab` now propagates metadata errors and requires a complete scan when it falls back to the files. The lookup threw and logged once. All 93 focused tests passed.
