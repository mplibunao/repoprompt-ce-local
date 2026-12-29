# Run ledger for the context pill while a reply streams

Request #374 · Local plan

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Show the current tab's selection in the context pill | Local checks passed | Builder and two reviewers | `fix(agent-mode): keep the context pill current while a reply streams` |

## 1. Show the current tab's selection in the context pill

- Each transcript update cleared the selection summary. To count the files again, the pill asked for a full export source, which looked up the worktree bindings. The drawer also watched every usage update.
- This replaces #390, which never merged. On review we dropped the tab index, IDs and revision from the cache. Only the stored selection determines the counts. A save from another window can change that selection without advancing the local revision.
- The review found two counts that could lag when tagging a file. The active tab now updates the pill after the write. An open drawer follows changes to the counts even when the write doesn't send a selection event. Only the context and token estimate pills watch usage directly.
- All four new tests failed on build 89 (`e32f0cf7b`). The first version of this fix also left the pill at 0 after the tab stored one tagged file. It now shows 1 before send. The transcript estimate went from 100 to 200 tokens without a recount. A workspace update replaced a full file with a code map at the same total. The binding provider ran once for the export source and never for the drawer summary. All 36 focused tests, lint and the `RepoPrompt` build passed.
- The live check with the drawer open and closed remains for the debug app. #385 covers writes without a selection event, #388 covers repeated lookups on drawer transitions and #677 covers stale rows after another window saves.
