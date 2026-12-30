# Run ledger for the context pill while a reply streams

Request #374 · Local plan

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Show the current tab's selection in the context pill | Local checks passed | Builder and two reviewers | `fix(agent-mode): keep the context pill current while a reply streams` |
| 2. Keep a file picked in a message | Local checks passed | None, written after the live check | `fix(agent-mode): keep a file picked in a message selected in its tab`, `fix(agent-mode): keep selected lines when a message mentions their file` |

## 1. Show the current tab's selection in the context pill

- Each transcript update cleared the selection summary. To count the files again, the pill asked for a full export source, which looked up the worktree bindings. The drawer also watched every usage update.
- This replaces #390, which never merged. On review we dropped the tab index, IDs and revision from the cache. Only the stored selection determines the counts. A save from another window can change that selection without advancing the local revision.
- The review found two counts that could lag when tagging a file. The active tab now updates the pill after the write. An open drawer follows changes to the counts even when the write doesn't send a selection event. Only the context and token estimate pills watch usage directly.
- All four new tests failed on build 89 (`e32f0cf7b`). The first version of this fix also left the pill at 0 after the tab stored one tagged file. It now shows 1 before send. The transcript estimate went from 100 to 200 tokens without a recount. A workspace update replaced a full file with a code map at the same total. The binding provider ran once for the export source and never for the drawer summary. All 36 focused tests, lint and the `RepoPrompt` build passed.
- The live check with the drawer open and closed remains for the debug app. #385 covers writes without a selection event, #388 covers repeated lookups on drawer transitions and #677 covers stale rows after another window saves.

## 2. Keep a file picked in a message

- In the live check, picking a file in the composer's `@` list raised the pill's count, but the open Selections page didn't show the file. After the send, the pill dropped it again and the tab didn't keep it.
- The pick and the send wrote only the tab's stored selection. The app stores what the file view shows before each token count and during a send, and the file view didn't have the file. The open panel didn't reload either, because that write sends no event. From the code, build 89 (`e32f0cf7b`) loses the file in the same way. Only the pill's early count came with item 1.
- Decision: the pick and the send now use the same kind of write as the panel's Add list. It stores the tab, updates the file view and sends the event. If the pill had only waited for the send, the file would still have been lost.
- Decision: the workspace is taken before the paths are looked up. A copy of a workspace has the same tab IDs, and the old write changed the first workspace that had the tab.
- Decision: a file that has selected lines keeps them when a message mentions it. Only a file that isn't selected, or is selected only as a code map, becomes a whole selected file. The lines are the user's own choice. The first version of this item replaced them with the whole file for good, and each send did it again. A review found that. In build 89 the lines came back, because the file view was stored over the change. The agent gets the file's content with the message either way, up to the limits for mentioned files.
- The first test opens the panel in a real window, tags a second file and stores the file view. With the old write, the tab kept only the first file and the panel never showed the second one. With the fix, both have two files, and the first file keeps its selected line. All 65 tests in six suites passed, along with formatting, lint and the `RepoPrompt` build.
- The second test tags a file with one selected line, together with another file, so that the panel loads its list again. With the old removal put back, the tab lost the line and the panel showed the whole file. With this change, both keep the line. All 66 tests in the six suites passed, along with formatting, lint and the `RepoPrompt` build.
- If I pick a file and then delete the mention, the file stays selected until I remove it in the panel. That comes from reading the code.
- In a chat that works in a worktree, a file that exists only there can still drop out, because the file view shows the main checkout. That also comes from reading the code.
- The live check has to be repeated with this change.
