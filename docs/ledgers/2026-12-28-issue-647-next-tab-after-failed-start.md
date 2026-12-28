# Run ledger: the next tab keeps its files after a failed agent start

Request: #647 · Plan: `plan.md` for #648 and #647, a local working file

When an agent start fails while its tab is in front, the tab that comes next must show its own files. It used to keep the file view of the removed tab, and the next snapshot stored those files in it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Load the state of the tab that comes to the front | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(workspace): load the next tab after a failed agent start` |

## 1. Load the state of the tab that comes to the front

- Decision: the recovery loads the next tab with the same code as a click on a tab (`showComposeTab`). That code also stops an older load, such as the one of the agent's tab. A click on another tab stops this load the same way. Source: review finding.
- Decision: until the tab is loaded, a snapshot keeps its stored files and doesn't read the file view. The rule is in `collectComposeTabSnapshot`, which every snapshot uses. Suspending the tab's snapshots, as an ordinary close does, isn't enough, because a switch to a third tab ignores the suspension. Source: orchestrator judgment.
- Decision: the load runs inside the recovery's own task. The caller of a cancelled start is itself cancelled, and a cancelled load stops halfway. Source: orchestrator judgment.
- Decision: a tab that I open during the recovery or during the load stays in front. Source: approved plan.
- Decision: if another window's session has taken the agent's tab over, the recovery brings that tab to the front, as before, and now loads its files. That includes a takeover before the recovery starts, when no other tab was in front in between. Source: orchestrator judgment and a review finding.
- Decision: a tab that was already in front is loaded too if another session took it over. The merge brings in the other session's files unless this window has changed them, and the file view would store the old ones again. Source: review finding.
- Decision: every merge of a document from the runtime goes through `showWorkspaces`. If the tab that waits for its load was in front before a merge, the tab in front afterwards takes its place. A tab that I clicked isn't the waiting one, so it stays as it is. If the tab is closed while it loads, the load runs once more for the tab in front. Source: review finding, the place is orchestrator judgment.
- Decision: a click on the next tab while it loads starts another load and ends the first one early. A sidebar row doesn't check whether its tab is in front already. Each switch therefore has an ID of its own, and only the newest one ends the state `isSwitchingComposeTab`. While that state is on, the recovery loads the tab again, and until then no snapshot reads the file view for it. Source: review finding.
- Decision: the newest tab switch ends the state `isSwitchingComposeTab`. It used to end only if the target was still in front, so opening another workspace during a load left it on. That also happened after an ordinary click. Source: review finding.
- Decision: the prompts chosen for copying aren't part of this. They belong to the workspace, and an ordinary close doesn't change them either. Source: orchestrator judgment.
- Decision: #648 turned out to be the same bug as #566, so the unsaved edits of other tabs are fixed there. Source: request.
- Decision: the tests save the agent's tab before the start fails. Without that, the workspace could equal its file once the tab was gone. The recovery then had nothing to save and skipped the step in which the other window closes its tab. That made one test fail in 2 of 320 runs. `fail` now checks that the step ran. Source: review finding.
- Evidence: twelve of the thirteen new tests fail without the change they check. In most of them, the app and the workspace file had another tab's file in the tab in front. The other one guards my own unsaved files during a takeover and passes either way. With the change, 184 tests passed in the seven suites that cover failed starts, tab selections and saves of the prompt.
- Deferred: the live check in the debug app.
- Deferred: #664, a file that I select while the next tab's tokens are still being counted. The tab counts as loading until the count is done, so the file isn't stored if I leave the tab then.
- Deferred: #654, the same gap after an ordinary merge, without a failed start.
