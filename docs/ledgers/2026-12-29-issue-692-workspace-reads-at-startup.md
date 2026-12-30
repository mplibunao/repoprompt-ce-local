# Workspace saves during headless startup

RepoPrompt CE #692. The second fix covers an unnecessary journal rewrite when a save finishes during an edit.

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Read the file and journal together | Implemented | Builder 692 | `fix(runtime): read the workspace and journal together at startup` |
| Keep the save that finished during an edit | Implemented | Builder 692 | `fix(runtime): keep the saved checksum and revisions across an edit` |

## Startup

The server could read the old file and the new journal. Its next edit used the new revision but put the old text back in another tab.

The approved fix tries once per workspace to take a shared lock without waiting. The windows share one runtime. The reader releases the lock before decoding either file. On a new profile, the reader didn't create the storage directory. On a read-only profile with the workspace locks removed, it didn't create any files (`optimized-lock-full.log`). Refresh already holds the lock. Migration and repair of an interrupted create use separate paths.

If the lock is busy or missing, the reader checks the file's identity across the journal read. A save replaces the file. The reader tries up to four times. If the file keeps changing, the workspace opens read-only with its saved text. The next automatic check, usually after a second, restores editing and brings back unsaved text from the journal. Text typed in the meantime stays in the window. Checks start a second apart and can slow to one every 30 seconds.

A stalled startup read can block a writer for two seconds per lock attempt. The app retries the command once. If it still times out, the notice says "Another process is using its file." Typed text stays in the window. While the writer waits, it holds the catalog lock. Saves of other workspaces can time out too.

## Two processes

I paused a headless reader between the file and the journal while a separate process saved tab A through the runtime. The reader then edited tab B through MCP. A third process compared the file with the reopened workspace. Each round used a fresh temporary profile and 5 MiB of text in A. I used one test build with a switch for build 89's startup reader.

| Reader | Writer and file | Reopened workspace | Log |
| --- | --- | --- | --- |
| Build 89 | No wait, `saved` and `second` | `old` and `edited` in 5 of 5 | `process2-original.log` |
| Fixed | Waited on the same workspace lock, `saved` and `second` | `saved` and `edited` in 5 of 5 | `process2-fixed.log` |
| Fixed, lock file missing | No wait, `saved` and `second` | `saved` and `edited` in 2 of 2 | `process2-missing.log` |
| Fixed, reader killed before editing B | Save finished after SIGKILL released the lock | `saved` and `second` in 2 of 2 | `process2-kill.log` |

The check used temporary hooks in the server. It didn't run the debug app.

## Startup time

The first version added 2.3 ms to the median for 50 saved workspaces (`paired-full.log`). Each lock lookup repeated the same calculation for the profile path. I moved that calculation to the point where the runtime creates its persistence coordinator.

I alternated the old and new readers in one process for 30 pairs after two warmups. One workspace had 250 tabs and 7 MB of text. The other 49 were small. The median for all 50 fell from 39.31 to 38.12 ms. With 7 MB of unsaved text in the journal, it fell from 73.67 to 69.95 ms (`optimized-paired-full.log`). These times cover the runtime's first read on a warm disk cache and exclude the rest of app launch.

In a separate run the median time under the lock for the large workspace was 0.88 ms after a save and 1.51 ms with unsaved text. The longest hold, including warmup, was 3.44 ms (`optimized-lock-full.log`). The writer retries every 10 ms. I didn't measure the writer's delay.

## A save during an edit

A save advances the saved revision without changing the working revision. That let an edit pass the revision check but write the old saved revision to the journal. The runtime also kept the old checksum, so its next file check reported an outside edit.

The edit now keeps the saved revisions of the workspace and each tab from the journal under the lock. The runtime copies back the saved checksum and records the answer with those revisions. When the local text has already won a conflict, a later edit keeps the outside file's checksum so the next check doesn't report another outside edit.

The test verifies that the next file check doesn't publish an event or change the journal. It then reopens the runtime and sends the same operation ID again. The runtime recognizes the repeat and returns saved revision 2 before and after the edit. Substituting the stale answer returned 1 and failed the assertion (`replay-stale-full.log`).

All 96 runtime tests passed, including 14 revision tests (`replay-runtime-full.log`). Formatting and lint passed (`replay-format-full.log` and `replay-lint-full.log`). The commit checks are in `preflight-1.log` and `preflight-replay.log`.
