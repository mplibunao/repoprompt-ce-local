# Run ledger: an ordinary save keeps the typed prompt

Request: issue #524 · Plan: `494-save-prompt-edits-on-quit-2026-12-26.md`, section A

An ordinary save, a Context Builder settings change or a tab that was still loading could replace the text I had just typed into the prompt editor. The run makes each of them keep that text. It ports two parts of upstream PR 1363. The rest is this repository's own code, because upstream has no fix for it or solves it differently (upstream PRs 1505 and 2153).

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The ordinary save keeps what was typed | done | pair (Claude Opus 5.6) | `fix(workspaces): keep typed prompt text in ordinary saves` |
| 2. Ledger and checks | done | orchestrator | the same commit, and `docs(ledgers): record the live checks for typed prompt text` |
| 3. Fixes from the review of the finished change | done | orchestrator | `fix(workspaces): pass stored prompt text to the runs of its tab` |

## Terms

- **Editor:** the prompt field under **Receiving-model instructions**.
- **Stored tab:** a tab in the window's own copy of the workspace, in memory. A save writes this copy.
- **Pending edit:** text that was typed into the editor and that its stored tab doesn't have yet. The window copies it 120 ms after the last key.
- **Version:** a per-workspace counter for tracked edits. Not every change moves it. A rename, for example, doesn't. The timer checks every 30 seconds and saves only when the version has moved since the last save. It skips a window that is switching or refreshing, and a workspace that is open in two windows.
- **Runtime:** the store that all windows of the app share. It writes a workspace's document to its journal first, and a save then writes it to `workspace.json`.

## 1. The ordinary save keeps what was typed

The six parts come from the approved plan, in its order:

1. A save reads the version together with the workspace, before it waits for a queued journal write. Ported from upstream PR 1363.
2. Context Builder settings that haven't changed aren't written again before every save. Ported from upstream PR 1363.
3. A write to a stored tab changes the editor only when it replaces the prompt and the editor shows that tab.
4. The window knows which tab the editor shows, and keeps the pending edit for that tab.
5. The pending edit is stored before the timed save compares versions, before a save or refresh copies the workspace, before a tab is loaded, before a save's retry, and before a run's output fills an empty prompt. It is also stored at 120 ms when the regular copy is skipped, for example while files are being selected.
6. A save takes the prompt from the stored tab, not from the editor.

- Decision: the window also shows the selected tab's prompt when the editor's tab is gone or was never loaded. That happens in a new window that opens on the first listed workspace, after a failed agent start removes the tab on screen, and when another window closes that tab. No tab load follows in these cases, so typed text would have belonged to no tab. Source: orchestrator judgment for the new window, review finding for the other two.
- Decision: a save puts the stored prompt into the editor when the two differ. This happens when another window saved newer text for the same tab. Before, the settings step of part 2 did it before every save. Without it, the next key would bring the older text back. Source: orchestrator judgment.
- Decision: stored text is passed at once to the runs bound to this window's tab, and only the prompt is. A run keeps its own copy of the prompt and writes it back when it ends, so it has to have the newest text. Source: orchestrator judgment for passing the text on, review finding for the rule.
- Decision: `loadComposeTabsFromWorkspace` loses its option to reload the prompt, because only tests still used it. Source: refactor review finding.
- Decision: the test for a refresh accepts a later save, although the plan wanted only the refresh's own save. The version can move during both attempts of that save on a slow machine, and the save then gives up. The test still checks that the refresh itself captured the text. Source: review finding.
- Evidence: each part was switched off once, with `PromptEditSaveTests` run each time, and `AgentAdmissionRecoveryTests` where the code touches it. The rows belong to `testTypedTextReachesItsOwnTab`.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | 1: the version is read after the wait | `testARunningSaveDoesNotMarkNewerTextAsSaved` | file `one`, not `two` |
  | 2: unchanged settings are written | row "saved at once" | one update of the tab strip, not none |
  | 3: every write to the tab reloads the editor | row "a setting changes at once" | editor `First`, not `typed` |
  | 3: a run's final commit leaves the editor alone | row "a run ends in the same tab" | `typed`, not `run result` |
  | 4: typed text isn't recorded | `testTextTypedBeforeTheFirstTabLoadIsSaved`, the test for the failed agent start below, and twelve rows | file `First`, not `typed` |
  | 5: not stored before the timed save, which a workspace switch uses too | rows "saved at once" (its timed save) and "another workspace is opened" | file `typed`, not `timed save`, and `settled`, not `typed` |
  | 5: not stored before the copy of the workspace | rows "files are being selected", "saved at once" (only its second half, the save command) and "the new tab loads its files". Row "a refresh follows at once" failed in some runs only, because the refresh also loads the tab, which can store the text too | stored tab `First`, not `typed` |
  | 5: not stored after the 120 ms copy | row "a selection is mirrored" | the tab never gets the text |
  | 5: not stored before a tab is loaded | row "the new tab isn't shown yet" | first tab `First`, not `typed` |
  | 5: not stored before the retry | row "a save retries at once" | the tab at the retry has `settled`, not `typed` |
  | A save doesn't try again | row "a save retries at once" | no second attempt |
  | 5: not stored before a run's output fills an empty prompt | row "a Context Builder run ends" | the run output `output`, not `typed` |
  | 6: the save takes the editor's text | row "another window saved newer text" | file `First`, not `newer` |
  | The save doesn't update the editor | row "another window saved newer text" | editor `First`, not `newer` |
  | No prompt is shown after the workspace list changes | `testTextTypedBeforeTheFirstTabLoadIsSaved` and row "another window saved newer text" | file empty, not `typed` |
  | No prompt is shown after a failed agent start | `testActiveRecoveryIsStructurallyNarrowAndPersistsExactRemoval` | editor `remove only me`, not `right prompt` |
  | Stored text isn't passed to the runs of its tab | rows "a selection is mirrored" and "a run is bound to another workspace" | the run's prompt `First`, not `typed` |

- Evidence: three more rows guard what already worked and have no part of their own: the closed tab, the rename of another workspace, and a run that ends in a workspace that isn't shown. These lines of the table were run again with the fixes under item 3: part 4, the retry, the text for the runs, and part 5 for the timed save, the copy of the workspace, the retry and the run's output. The others are from the first commit, and their code hasn't changed since.
- Evidence: 592 tests in 45 suites that touch the editor, tabs, saves, Context Builder or MCP prompts pass on `c6f7e6b7a` with the first commit.
- Evidence: the live checks passed on `7dd0e3170` on December 27, 2026. I typed while a tab was loading, right before a save, right before a switch to another workspace, and during a Context Builder run. I also relaunched the app. A build without this change lost the text in the first three cases, in every trial that counted. The steps and results are in the pull request description.
- Not run: the plan's live check for unfinished input-method text, which needs real key presses in a focused window. The live checks also don't cover text typed in the last 120 ms before a Context Builder run ends. Only a test does.

### Not fixed

- Text typed during a workspace switch, after the switch has saved the old workspace, goes to the old workspace's tab in memory. The switch back reads the runtime's copy or the file, so the text is lost unless another save of the old workspace, such as a rename, comes first.
- A prompt that MCP or a run writes replaces text typed into the same tab, as before.
- When the workspace list reloads just after this window's own journal write reached the shared runtime, but before the window has its result, the document counts as changed. Text stored since that write is then replaced in the tab. The editor shows it until the next save or refresh. Before this change a refresh kept the editor's text there.
- A pinned tab or a tab with a loaded chat keeps this window's older text when another window saves a newer one, and the next save writes the older text back (#493).
- Quitting right after typing still loses the edit (#494).

### Saves that behave differently

Part 1 is in the function that all saves use. When the version moves during the wait, a rename, a hide, a folder change, a preset change and the save before an agent start now use their one retry. The saves that clean up duplicate workspaces and that restore a merged one never retry, so they now stop with their existing error.

### Found on the way, not part of this change

Each of these is also in build 80. None has an issue number yet.

- After a failed agent start, the recovery can replace the whole workspace with the runtime's copy and mark the current version as saved. Text that was stored but not saved yet is then lost. I read this in the code.
- A window that opens after a relaunch can create a second `Default` workspace when the old `workspacesIndex.json` doesn't exist. I saw this in a test.
- A save from **Save Workspace** that gives up after its retry shows nothing. The text stays unsaved until a later save. The timer is one, but it isn't a guarantee, because it skips the cases named under "Version". I read this in the code.

## 2. Ledger and checks

- Evidence: `make dev-format` changed nothing after the last edit, and `make dev-lint` and the commit preflight pass. The result of the full `pr-ready` check is in the pull request description.
- Size of the whole change: 113 added and 25 removed lines of source. The new test file has 544 lines, where the plan expected about 330. The difference is one test, five rows and a second half of the row for the other window, for cases the plan didn't have, and the checks that keep the rows reliable on a slow machine.

## 3. Fixes from the review of the finished change

- Decision: stored text goes straight to the runs bound to this window's tab, in the same step in which it is stored, and it changes nothing but their prompt. The row "a run is bound to another workspace" covers the rule. Source: review finding.
- Decision: the row for the retry records the second attempt and the tab's text at that point. It accepts only a completed save or one that gave up after its second attempt. Before, it passed for every outcome but a completed save. Source: review finding.
- Decision: the test for a waiting save releases the held write when it ends, also after a failed wait. Source: review finding.
- Decision: two rows cover what had no test: a word typed into an empty prompt right before a Context Builder run ends, and typing right before a switch to another workspace. Source: review finding.
- Decision: the live checks count a trial only when the app's log shows that the text arrived before the save. Any other trial is inconclusive. What the first save wrote and what a later timed save wrote are separate results. Source: review finding.
