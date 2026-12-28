# Run ledger: a tab keeps its files when another window closes or changes it

Request: #654 · Plan: none, the request gave the approach

If another window closes the tab in front or changes its files, a merge updates the tab, but the file view kept the old files and stored them again.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Show the files of the tab in front after a merge | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(workspace): don't count another file order as a change`, `fix(workspace): show the files of the tab in front after a merge` |

## 1. Show the files of the tab in front after a merge

- Decision: the repair is in `showWorkspaces`, because every merge of a document from the runtime goes through it. #647's marks for the recovery after a failed start are now one mark, and two of its rules are gone. Source: request.
- Decision: another tab in front gets the same load as a click on a tab. Other files in the same tab go through the selection coordinator's mirror, which already shows changes from MCP tools and keeps older snapshots from winning. A full load would also reset open folders and the chosen view. Source: orchestrator judgment.
- Decision: a merge during a workspace switch marks the tab, and the end of the switch loads it. The user can cancel the switch, and the old workspace then stays. Source: review finding.
- Decision: one load runs at a time. It repeats until the tab in front has the files that are stored, and while a click on that tab is loading it once more. The recovery waits for it. Source: review findings, the second from #647's second review.
- Decision: another order of the same files isn't a change. Loading a tab doesn't keep the stored order, so a window could save its own order over files that another window had added. Parts of files and the code map setting are still compared exactly. The merge compares the same way, because a file that is deselected and selected again moves to the end of the list. This is a commit of its own, because it also helps without the rest. Source: review findings and request.
- Decision: a file selected less than 0.15 seconds before a merge can be lost. Storing the file view before each merge would close that gap, but it could count values that nobody changed as changes and make two windows save in turns. Source: orchestrator judgment.
- Evidence: without the change, all seven new tests fail. The other window kept the old files, or it stored another order. The test that ordinary typing doesn't start an extra load fails there only in its setup, so it's a guard. With the change, 195 tests passed in the nine suites that cover failed starts, tab selections, saves of the prompt and the two windows, along with lint and the `RepoPrompt` build.
- Deferred: the live check in the debug app.
