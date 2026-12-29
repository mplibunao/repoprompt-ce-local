# Run ledger: Clicking another tab while a workspace opens keeps the files of both

Request: #687 · Plan: none, the request approved a short plan

A click on another tab before a workspace's folders were loaded stored an empty file view in one or both tabs.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Keep stored files until the file view has them | done | none, written by the orchestrator; pair, two for reviews and two for refactor passes | `fix(workspace): keep tabs' files if I click while a workspace opens` |

## 1. Keep stored files until the file view has them

- Decision: the workspace switch records whether the folders are shown, in `areFoldersShown`. While they aren't, tabs don't store the file view, and a load doesn't count as done. A first version marked single tabs instead. Its review found four orders of events that such a mark misses, such as a tab with open folders but no files. Source: review finding.
- Decision: the load after the folders covers the tab that's in front then, and goes through `applyComposeTabHeavyFileState` like a click. That replaces a second copy of the load. Source: orchestrator judgment.
- Decision: that load leaves a tab alone that was clicked and loaded after the folders were shown, because its files can have been changed since. Source: review finding.
- Decision: a load that shows all of a tab's files clears the tab's mark itself. Otherwise the end of a switch to a workspace without folders loaded its tab a second time. Source: review finding.
- Decision: the load after the folders only runs if the file view belongs to the tab in front. If another window closes that tab during the switch, the next tab gets all of its state at the end of the switch. Source: refactor pass.
- Decision: a load counts as done only if the file view shows what the tab has stored by then. Another window can save newer files for the tab while the load runs. Source: review finding.
- Decision: clicks during a workspace switch are still possible. Blocking them would need a new state in the window for a problem that no longer loses anything. Source: orchestrator judgment.
- Decision: if the end of the switch clears the file view's tab while a clicked tab is still loading, that tab is marked and loaded again. Until then, it doesn't store the file view. The switch's listener still clears that tab, because keeping it would change which parts of files the view looks up after every switch. Source: review finding.
- Decision: open folders that aren't loaded yet stay in the tab's list, and open once they are. A workspace's folder is shown before its subfolders are loaded, so a tab could drop them. Source: review finding.
- Decision: a blank tab that's created after the next workspace is active, but before its folders are loaded, can take over an open subfolder from the workspace before it, if both have the same folder. It's a limit without its own code, because nothing is lost. Source: request.
- Evidence: the main test clicks another tab while the old workspace closes, before the new folders are shown, once they are, and as the switch ends. Once the folders are shown, it also ticks a file in the tab in front. It checks files and open folders in both windows and in the workspace file. Without the change, the tab that was left loses its files each time, and the clicked tab loses them too if the click comes before the folders.
- Evidence: two gaps in earlier versions of this change have a case that failed on them: another window closes the tab in front during the switch, and a click as the switch ends. In both, the next tab had no files. A third test lets the other window save newer files during the load after the folders.
- Evidence: the three tests passed three times in a row. 296 tests passed in the suites around them, along with lint.
- Deferred: the live check in the debug app, for #687.
