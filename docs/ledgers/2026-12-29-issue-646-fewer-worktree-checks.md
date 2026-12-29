# Run ledger: an idle window checks its worktrees less often

Request: #646 · Plan: a local working file, cut down by the request before the work started. What still applies is below

Each window listed the worktrees of each of its Git folders every 2.5 seconds, also in the background. The run ports the growing wait from upstream PR 1600. One check also lists a repository once and uses that listing for every folder whose exact path is in it. Other folders still list for themselves.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Fewer `git worktree list` runs in an idle window | done | pair for the change and its second round, orchestrator for the third, a Codex reviewer, engineer for the cleanup, two last reviewers from other model families | `perf(git): check worktrees less often while nothing changes` |

## 1. Fewer `git worktree list` runs in an idle window

- Decision: the wait after an unchanged check doubles from 2.5 to 30 seconds, as in upstream PR 1600 (`8c74cce3c`). Source: request.
- Decision: upstream PR 1159, one listing shared by all windows for 2.5 seconds, isn't ported, because windows whose waits have grown rarely check within the same 2.5 seconds, so it would save about two processes a minute and add a cache that every worktree change has to clear. Source: request.
- Difference from upstream: the focused window stops at 5 seconds. Upstream goes to 30 there too. A branch switched in a terminal should show in the window in front within a few seconds. Source: request.
- Difference from upstream: a window that gets the focus checks at once. Upstream lets a wait that has started run to its end. Focus cancels a task that only sleeps, so the check loop itself never restarts and two periodic checks of a window can't overlap. A branch switch, a refresh or a new folder can still overlap with one. Source: request, orchestrator judgment for the form.
- Difference from upstream: the 5-second status check, which runs while a Git diff is included, no longer lists worktrees. In upstream it does, so a window with that setting never settles. Source: request.
- Difference from upstream: the checkouts of one repository share a listing within one check, and the app doesn't keep the listing after it. Upstream uses the shared listing of upstream PR 1159 here. Source: request.
- Decision: a folder uses another folder's listing only if the listing has a record at exactly its path. Otherwise it lists for itself, as before. Source: orchestrator judgment.
- Decision: folders are grouped by the Git directory found on disk, not by a cached one, which can belong to a folder that was deleted or replaced. Source: orchestrator judgment.
- Decision: a folder that is no longer a checkout is skipped, and a request for it is refused. Source: review findings, request.
- Decision: when a check overlaps with a refresh or a branch switch, the one that started later sets the folder's branch, in the status actor and in the view model. A switch counts from the moment it's done. Before this rule, a slow check could put the branch from before a switch back. A refresh that started during a check counts even if the check read a newer branch after it. The next check repairs that. Source: review findings, request.
- Decision: a cancelled read stores nothing in the status actor, and the view model takes nothing from a cancelled check. Source: review findings.
- Decision: folders given through a symlink, and some repositories with an external Git directory, still list once per checkout. That's the behavior from before. Source: review finding, declined.
- Decision: a change, a new folder, an explicit refresh or an opened Git popover shortens the next wait, not the one that is running. Each of them reads the state it needs right away. Source: request, review finding.
- Evidence: `git worktree list` runs a minute, counted in a test with a wrapper around `git`. "Before" is build 89 (`e32f0cf7b`), counted for one minute. The other columns are this change on top of it, counted for two minutes once the wait had grown. The folders belong to one repository:

  | Folders and windows | Before | Not in front | One window in front |
  | --- | ---: | ---: | ---: |
  | 1 folder, 1 window, 1, 10 or 50 worktrees | 23 to 24 | 2 | 12 |
  | 5 folders, 1 window, 10 worktrees | 120 | 2 | 12 |
  | 5 folders, 2 windows, 10 worktrees | 240 | 4 | 14 |
  | 1 folder, 1 window, Git diff included | 35 | 2 | not counted |

- Evidence: after a branch switch in a terminal, the view model of the window in front had the new branch after 2.9, 3.1 and 4.6 seconds. The one behind still had the old branch four seconds after the switch, and had the new one 0.03 seconds after it got the focus. For this its wait was set to an hour.
- Evidence: 16 suites with 148 tests pass, with the 13 new ones among them. Each new test failed in at least one run with a part of the change switched off. The runs with four parts off, and the two about periodic and cancelled checks, used an earlier version of this change with the same code in these places:
  - Four parts off together (the growing wait, the check at focus, the shared listing, the status check without a listing): six tests failed.
  - Four safeguards off together (the exact-path rule, the short wait after a changed branch and while the popover is open, and the rule that activity during a check keeps the wait short): four failed.
  - One part off at a time, in twelve runs: overlapping periodic checks, a cancelled check, the order of checks in the status actor and in the view model, and eight parts of the rule about a folder that is no longer a checkout. At least one test failed each time.
- Not checked in this run: the change in the debug app.
- Not part of this change: #723, #724 and #726.
