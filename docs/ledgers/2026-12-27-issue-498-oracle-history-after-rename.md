# Oracle history after a workspace rename

I want to reopen and continue Oracle chats saved under either workspace name. This part of #498 builds on #571 and the group counting rule from #546.

| Item | Outcome | Commit |
|---|---|---|
| 1. List chats without deleting files | done | Keep older Oracle chats on disk when listing workspace history |
| 2. Save each chat in its original folder | pending | |
| 3. Restore and open the requested conversation | pending | |
| 4. Continue the original group | pending | |

## 1. List chats without deleting files

I used the workspace ID lookup from #571 and counted populated folders before choosing a copy. With two populated folders I show both histories once per chat ID. With one I apply the display limit to conversations and keep whole groups for running requests and bindings in open or stashed tabs. Past the limit I read each group header because a later chat can identify an earlier one as a lane (one model’s chat in the group). Listing leaves the files untouched.

With the revised `testHistoryLimitKeepsOrDropsWholeOracleGroups` and the source from `0ad48fb53`, 11 file checks failed. It caught three missing lanes past the limit and two more after their group stopped running. I checked file contents after both listings and the order of the visible rows. All 45 tests passed across `ChatHistoryJSONOnlyTests`, `WorkspaceSessionHistoryTests` and `DebugProfilePersistenceIsolationTests`.
