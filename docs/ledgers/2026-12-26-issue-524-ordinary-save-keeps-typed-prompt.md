# Run ledger: an ordinary save keeps the typed prompt

Request: issue #524 · Plan: `494-save-prompt-edits-on-quit-2026-12-26.md`, section A

An ordinary save, a Context Builder settings change or a tab that was still loading could replace the text I had just typed into the prompt editor. The run makes each of them keep that text. It ports two parts of upstream PR 1363. The rest is this repository's own code, because upstream has no fix for it or solves it differently (upstream PRs 1505 and 2153).

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The ordinary save keeps what was typed | done | pair (Claude Opus 5.6) | `fix(workspaces): keep typed prompt text in ordinary saves` |
| 2. Ledger and checks | done | orchestrator | the same commit |

## Terms

- **Editor:** the prompt field under **Receiving-model instructions**.
- **Stored tab:** a tab in the window's own copy of the workspace, in memory. A save writes this copy.
- **Pending edit:** text that was typed into the editor and that its stored tab doesn't have yet. The window copies it 120 ms after the last key.
- **Version:** a counter per workspace that moves with every change. The 30-second timer saves only when it has moved since the last save.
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
- Decision: storing a pending edit also announces the tab to MCP connections. A run on that tab keeps its own copy of the prompt and writes it back at the end, so it would otherwise replace the typed text with an older one. Source: orchestrator judgment.
- Decision: `loadComposeTabsFromWorkspace` loses its option to reload the prompt, because only tests still used it. Source: refactor review finding.
- Decision: the test for a refresh accepts a later save, although the plan wanted only the refresh's own save. The version can move during both attempts of that save on a slow machine, and the save then gives up. The test still checks that the refresh itself captured the text. Source: review finding.
- Evidence: each part was switched off once in the final code, with `PromptEditSaveTests` and `AgentAdmissionRecoveryTests` run each time. The rows belong to `testTypedTextReachesItsOwnTab`.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | 1: the version is read after the wait | `testARunningSaveDoesNotMarkNewerTextAsSaved` | file `one`, not `two` |
  | 2: unchanged settings are written | row "saved at once" | one update of the tab strip, not none |
  | 3: every write to the tab reloads the editor | row "a setting changes at once" | editor `First`, not `typed` |
  | 3: a run's final commit leaves the editor alone | row "a run ends in the same tab" | `typed`, not `run result` |
  | 4: typed text isn't recorded | `testTextTypedBeforeTheFirstTabLoadIsSaved`, the test for the failed agent start below, and nine rows | file `First`, not `typed` |
  | 5: not stored before the timed save | row "saved at once" | file `typed`, not `timed save` |
  | 5: not stored before the copy of the workspace | rows "files are being selected", "saved at once", "the new tab loads its files" and "a refresh follows at once" | stored tab `First`, not `typed` |
  | 5: not stored after the 120 ms copy | row "a selection is mirrored" | the tab never gets the text |
  | 5: not stored before a tab is loaded | row "the new tab isn't shown yet" | first tab `First`, not `typed` |
  | 5: not stored before the retry | row "a save retries at once" | file `settled`, not `typed` |
  | 6: the save takes the editor's text | row "another window saved newer text" | file `First`, not `newer` |
  | The save doesn't update the editor | row "another window saved newer text" | editor `First`, not `newer` |
  | No prompt is shown after the workspace list changes | `testTextTypedBeforeTheFirstTabLoadIsSaved` and row "another window saved newer text" | file empty, not `typed` |
  | No prompt is shown after a failed agent start | `testActiveRecoveryIsStructurallyNarrowAndPersistsExactRemoval` | editor `remove only me`, not `right prompt` |
  | The stored edit isn't announced | row "a selection is mirrored" | nothing announced, not `typed` |

- Evidence: three more rows guard what already worked and have no part of their own: the closed tab, the rename of another workspace, and a run that ends in a workspace that isn't shown.
- Evidence: 592 tests in 45 suites that touch the editor, tabs, saves, Context Builder or MCP prompts pass on `c6f7e6b7a` with this change.
- Not tested: the line that stores a pending edit before a run's output fills an empty prompt. No test fixture runs Context Builder from the window.
- Not run: the live checks. They are in the pull request description: the plan's two, and a third for the first case in #524.

### Not fixed

- Text typed during a workspace switch, after the switch has saved the old workspace, goes to the old workspace's tab in memory. The switch back reads the runtime's copy or the file, so the text is lost unless another save of the old workspace, such as a rename, comes first.
- A prompt that MCP or a run writes replaces text typed into the same tab, as before.
- When the workspace list reloads just after this window's own journal write reached the shared runtime, but before the window has its result, the document counts as changed. Text stored since that write is then replaced in the tab. The editor shows it until the next save or refresh. Before this change a refresh kept the editor's text there.
- A pinned tab or a tab with a loaded chat keeps this window's older text when another window saves a newer one, and the next save writes the older text back (#493).
- Quitting right after typing still loses the edit (#494).

### Saves that behave differently

Part 1 is in the function that all saves use. When the version moves during the wait, a rename, a hide, a folder change, a preset change and the save before an agent start now use their one retry. The saves that clean up duplicate workspaces and that restore a merged one never retry, so they now stop with their existing error.

### Found on the way, not part of this change

None of these has an issue yet.

- When a deleted agent session was linked in several workspaces, the app saves them one after the other from copies it took at the start. Text stored in the second workspace while the first one saves is marked as saved without being written. I read this in the code.
- After a failed agent start, the recovery can replace the whole workspace with the runtime's copy and mark the current version as saved. Text that was stored but not saved yet is then lost. I read this in the code.
- A window that opens after a relaunch can create a second `Default` workspace when the old `workspacesIndex.json` doesn't exist. I saw this in a test.
- A save from **Save Workspace** that gives up after its retry shows nothing. The timer saves the text within 30 seconds. I read this in the code.

## 2. Ledger and checks

- Evidence: `make dev-format` changed nothing after the last edit, and `make dev-lint` and the commit preflight pass. The result of the full `pr-ready` check is in the pull request description.
- Size: 98 added and 25 removed lines of source. The new test file has 447 lines, where the plan expected about 330. The difference is one test, two rows and a second half of the row for the other window, for cases the plan didn't have, and the checks that keep the rows reliable on a slow machine.
