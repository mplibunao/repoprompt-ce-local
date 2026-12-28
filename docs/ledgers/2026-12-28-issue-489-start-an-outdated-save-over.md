# A save starts over when another window's change arrives before it is sent

Request: #489 · Plan: `workspace-saves-2026-12-27.md` (local, not committed)

When two windows show the same workspace, a save in one window could undo a change that the other window had just made. The save reported success.

The runtime (`DomainWorkspaceContextAuthority`) holds the saved workspaces for the whole app and gives every saved version a revision. Every window works on a copy of its own. The base is the runtime's version that such a copy comes from. A save sends the window's copy together with the newest revision that the window knows, which is normally that of the base. The runtime refuses the save if it has a newer revision.

A save made its copy first and then waited twice: for the end of an earlier write to the journal, and for the runtime's list of workspaces. Only then did it read the revision. If the window took in another version during a wait, the old copy went out with the new revision, and the runtime accepted it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Start a save over when its copy is outdated | done | Second look: #568 rule and #489 | `fix(workspace): save what the window has` |

## 1. Start a save over when its copy is outdated

- Decision: a save remembers the base that its copy comes from. Right before it sends the copy, it compares that base with the current one. If the base is another one and the window's copy differs from what the save would send, the save starts over with the window's copy. Source: user.
- Decision: it starts over at most once, with the retry that already existed for an edit made during a save. If another version arrives during the second try, the save fails with `localSavePreparationRetryExhausted`, and the workspace counts as unsaved. At a quit, or when no timer runs, a queued save that failed like this runs once more as a whole, as before. Source: user, and the acceptance criteria in #489.
- Decision: if the save fails like this and the newest version is only in the journal, the window marks the workspace as unsaved, although it may have no edits of its own. Otherwise ⌘S in such a window would show no alert, and the next save would find nothing to do, while the other window's newest text can be missing from the file. Source: review finding.
- Decision: a save asks the runtime whether it knows the workspace, because an unknown one has to be created. It now asks before the comparison, so nothing is left to wait for between the comparison and the write. Source: user.
- Decision: a base that changes alone isn't a reason to start over. That happens when the runtime confirms a write of this window, and the save then still has the newest content. Source: my own choice.
- Decision: the plan had a larger change for #489, which would also make the runtime refuse every write without a revision. This is only the part that stops the loss described in #489. Source: user.
- Evidence: `testASaveDoesNotUndoATextThatArrivesBeforeItIsSent` holds a save right before the comparison and lets another writer save a new text there, once or twice. With the code before this change, both cases fail in three runs out of three: the save puts the old text back into the file and into the runtime. The second text goes only into the journal. The test then expects the alert, and that the next save writes this text into the file. Both fail without the mark. A mark after every such failure isn't right either: a save that runs beside this one can have written everything, and `testOnlyAManualSaveThatLeavesEditsBehindSaysSo` then fails. The test doesn't show that the question to the runtime comes before the comparison, because it holds the save between the two.
- Evidence: with the change, all 273 app tests in the 21 suites from the [ledger of #568](2026-12-28-issue-568-keep-the-edits-of-a-refused-save.md) pass, and so do all 83 tests of the runtime. The app and `repoprompt-mcp` build. The debug app hasn't been checked.
- Known and left: at the end of a save, the name and the hidden state that it sent are written back into the window. If another window renames or hides the workspace while the save is being written, the next save undoes that. A comment on #489 has the steps. Source: my own check of the code.
- Known and left: if the runtime refuses a write of this window because of a newer version, the window records the new revision at once, but the version itself arrives a moment later. A save that runs in between passes the comparison, because it looks at the base, and undoes the newer version. #488 describes how a window can record a revision without its version. Source: review finding.
- Known and left: two saves of the same workspace from two windows can still reach the runtime at the same time, and the later one then replaces the earlier one. #491 has the same cause. Source: approved plan.
