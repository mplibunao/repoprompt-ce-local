# Run ledger: warn before edits in a read-only workspace are lost

Request: #716 · Plan: `716-read-only-workspace-2026-12-31.md` (local, not committed)

The app makes a workspace read-only when it can't trust one of the workspace's files, for example a damaged journal. The journal is the file that keeps edits until they are saved. The window still takes text that the app can't keep. This run makes the window say so, and makes an ordinary close or quit ask before that text is lost.

The runtime (`DomainWorkspaceContextAuthority`) holds the saved workspaces for the whole app. Its catalog lists them. Each window works on copies of its own.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Warn while editing | done | pair · Orchestrate 1/2: #716 warn while editing, engineer · Refactor: #716 item 1 | `fix(workspace): warn while a workspace is read-only` |
| 2. Ask before an ordinary exit loses edits | pending | | |

## 1. Warn while editing

- Decision: the window keeps the health of the catalog apart from the health of each workspace. A damaged catalog blocks every save, also of a workspace whose own files are fine, so a good check of one workspace must not clear the warning. Source: approved plan.
- Decision: the banner appears after two seconds. The runtime checks its files again about a second after launch, and the window doesn't mention a refusal that ends there. Recovery, a switch, or a close clears it at once. Source: approved plan.
- Decision: the banner is only for a workspace that the runtime itself made read-only. It doesn't appear for a temporary or removed workspace, for a conflict with another program's change, or for a write that fails for another reason. Source: approved plan.
- Decision: for a read-only workspace, both **Workspace Not Saved** and **Workspace Switch Blocked** advise copying the edits, also when the save gave up for another reason first. Saving again can't help then. The log keeps the original reason. Source: approved plan, and a review finding for the log.
- Decision: the answer to a failed write no longer changes a workspace's health in the window. It has the health from before the write. If the runtime found the file damaged in the meantime, that answer took the warning away. Source: review finding.
- Evidence: four new tests in `PromptEditSaveTests` cover a damaged journal, a recovery during the delay, an older write that fails after a refusal, and a damaged catalog in an open window and in a new one. I switched off each protection alone, and one of the four tests failed each time. The protections are the delay, the advice, the advice after another failure, the catalog's health in both kinds of update, and the rule for a failed write.
- Decision: the helpers that build the arguments of a workspace update stay as they are, although four places repeat them. That is older than this change. Source: refactor review, and orchestrator judgment.
- Known and left: a check that takes longer than the delay can show the banner for a moment. Source: approved plan.
- Known and left: a save that ends in a conflict can also carry a workspace's older health (`saveWorkspace` in `DomainWorkspaceContextAuthority`). It needs a file that gets damaged during that save, and the next refused save brings the warning back. Source: the item's agent, from the code.
