# Run ledger: the last prompt edit is saved at quit

Request: issue #494 · Plan: `494-save-prompt-edits-on-quit-2026-12-26.md`, section B

Text typed right before a quit was lost, because no quit step saved a workspace. The run makes the quit save the open workspaces, for at most 3 seconds. It builds on the change for #524, which `docs/ledgers/2026-12-26-issue-524-ordinary-save-keeps-typed-prompt.md` records, and uses its terms.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Quit saves the open workspaces within the limit | done | pair (Claude Opus 5.6) | `fix(workspaces): save the last prompt edit at quit` |
| 2. Ledger and checks | done | orchestrator | the same commit |

## Guarantee

Text typed into the prompt editor right before a quit is there after the next launch, **when one window shows the workspace**. The quit does what the timer would do at its next tick, for at most 3 seconds.

**Two windows on one workspace are outside the guarantee**, whichever tabs they show. That is the limit #493 records.

- While both are open, the timer's conditions skip the workspace. The last edit is lost, as today.
- When one window was closed just before the quit, the other one is the only window left and saves the whole workspace. Every pinned tab in it, and every tab with a loaded chat, even an idle one in the background, can still be the copy from before the first window's last edit. The save then writes that old text over the new one. Today the timer does that within 30 seconds, but a quick quit keeps the text. With this change a quick quit can lose it too.
- For any other tab the remaining window has taken over the new text and keeps it.

## 1. Quit saves the open workspaces within the limit

The three parts come from the approved plan:

1. The saves of one window and workspace run one after another, also while the window closes. Ported from upstream PR 1092 (`c732dfff8`), in a smaller form.
2. The save at quit: the timer's save, run once under the timer's conditions.
3. The step in the quit sequence, with the limit of 3 seconds for all windows together.

- Decision: a save that gives up is repeated once at quit and in a window that is closing. This goes beyond the plan, which runs the save once. A save gives up when the version moves during both of its attempts, and one typed edit moves it up to three times: when it is stored, after about 120 ms and after about 400 ms. In normal use the next timer tick repairs that, but here no tick follows. In a throwaway test where preparing a save took 250 ms, the save at quit gave up after 0.5 seconds and the text was lost. With 100 ms it was kept. Source: orchestrator judgment for the quit, review finding for the closing window.
- Decision: only a save that gave up is repeated, not one that was rejected for a conflict. After a conflict the window already has the other window's newer revision, so a repeat would write its older text over it. A throwaway test showed that, and `testACloseSaveLeavesNewerTextFromAnotherWindowAlone` now covers it. Source: orchestrator judgment.
- Decision: no repeat during a workspace switch or a refresh. Both run a save of their own that isn't queued, and a repeat beside it could write an older document over a newer one. No committed test covers this condition. Source: review finding.
- Decision: the quit waits for all queued saves of a window, not only for those of the workspace it shows. Otherwise a save of another workspace could still write after the quit has moved on. Source: orchestrator judgment.
- Decision: a save that fails at quit writes one line to the log, with the workspace's ID and the kind of failure, because #494 asks for it. The limit writes its own line. I read both back from the system log once. The line can also name a save that failed right before a later one succeeded. Source: issue #494.
- Decision: a queued save looks up its file after the wait, because a rename can move the file in between. Source: orchestrator judgment.
- Decision: the timer's extra check for a running recovery is gone. The save itself makes the same check before it stores or captures anything. Source: review finding.
- Decision: the helper that opens a test window now holds it weakly. Otherwise the test for a window that disappears before the quit would keep that window alive itself. Source: orchestrator judgment.
- Evidence: each part was switched off once, with `PromptEditSaveTests` run each time.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | The save at quit | `testQuitSavesTheLastEdit`, two rows, and `testSavesOfOneWorkspaceRunInOrder`, row "command S, then the timer" | `First` or `held`, not `newest` |
  | The pending edit is stored before anything waits | row "the quit comes before the window disappears" | the tab has `held` when the quit starts |
  | Closing keeps the running saves | rows "the quit comes before the window disappears" and "the window disappears before the quit" | a write during the hold, and the window gone too early |
  | Teardown waits for the saves | row "the window disappears before the quit" | the window is gone, and the file has `First` |
  | A save waits for the earlier ones | the same two rows, `testABlockedSaveDoesNotHoldUpTheQuit`, and row "the timer, then command S" | `held` in the file and after a relaunch |
  | The queued working commit is canceled before the wait | rows "the window disappears before the quit" and "the timer, then command S" | `held` after a relaunch |
  | The timer's conditions at quit | `testQuitLeavesAWorkspaceAloneThatTheTimerWouldSkip`, both rows | the file or the journal changed |
  | Only the condition for two windows | its second row | the file and the journal changed |
  | The limit | `testABlockedSaveDoesNotHoldUpTheQuit` | the quit never went on |
  | The cancel after the limit | the same test | the file changed after the quit went on |
  | A save canceled while it waits doesn't run | the same test | the journal changed |
  | No timer tick during a quit | the same test | the file changed |
  | The repeat at quit | row "typed in the same turn" | `First`, not `newest` |
  | The repeat in a closing window | row "the close save gives up before the quit" | `First`, not `newest` |
  | The repeat only after giving up | `testACloseSaveLeavesNewerTextFromAnotherWindowAlone` | the other window's `newer` was overwritten |

- Evidence: three parts have no committed test that fails without them. The timer skips a tick while another save runs, but without that the tick only waits its turn. The limit also cancels queued working commits, but no test has one queued at that moment. The condition against a repeat during a switch or a refresh was only checked with a throwaway probe. No test covers a cancellation between a save and its repeat either.
- Evidence: `PromptEditSaveTests` (8), `AgentAdmissionRecoveryTests` (40), `WindowLaunchRestoreTests` (15), `ContextBuilderGracefulShutdownTests` (14) and `AppTerminationSignalRoutingTests` (3) pass. `make dev-lint` passes.

### Where the code differed from the plan

- The plan counted on one version move for a typed edit. The change for #524 stores the edit earlier and counts that as a move of its own, so there are up to three. That is why the repeat is needed.
- The change for #524 stores a pending edit with `storePendingPromptEdit()`, which also passes the text to the runs of its tab. The quit uses that function as it is and has no path of its own.
- The plan expected the runtime to reject a save that overlaps a newer one. Often it doesn't, because the window learns the new revision in time. The damage is then that the older save brings its text back. The order of the saves prevents both.
- When the quit comes before the window disappears, no text is lost even if closing cancels the running saves. That test row therefore checks that nothing is written during the hold.

### Not fixed

- **Two windows on one workspace**, as described in the guarantee (#493).
- **A quit during a workspace switch or a refresh.** The timer's conditions skip the window. A queued save that gives up during a switch isn't repeated either, and the old workspace gets no further tick. In a probe the repeat kept the text in three of four such switches, but it would run beside the switch's own save.
- **An update install.** The updater can start the quit from a main-queue callback, where no main-actor task runs. That is #72.
- **A file that another program replaced.** A save overwrites it when the runtime hasn't noticed the change yet, now also at a quit (#523).
- **A crash or a forced quit** still loses up to 30 seconds of typing.
- **Saves that don't go through the queue** still overlap with the others, for example a rename, a refresh, or the save at the end of a Context Builder run (#491). A working commit that is already writing when a newer one replaces it belongs here too: the next save doesn't wait for it.
- **A quit within about 30 seconds of a launch** rewrites the file once with new dates, because a window that hasn't saved yet has no saved version.

### Effect on known problems

- Recovery after a failed agent start can drop text that isn't saved yet. That is slightly easier to reach now: while a save waits, its text isn't in the journal, so a recovery at that moment can drop it. I read this in the code.
- The second `Default` workspace after a relaunch and the silent **Save Workspace** aren't affected.

## 2. Ledger and checks

- Evidence: the commit preflight passes. The result of the full `pr-ready` check is in the pull request description.
- Size: 111 added and 48 removed lines of source, where the plan expected about 92 added. The difference is the repeat and the log line for a failed save. The tests have 247 added lines.
- Not run: the live checks. They are in the pull request description. No test covers the call in `applicationShouldTerminate`, so only they do.
- Refactor pass: three suggestions, none taken. Merging the timer's save handle into the list of queued saves would remove about three lines, but it needs a new structure for the entries and touches the recovery code. The other two, a rename and a shared helper for stopping the timer, don't remove any lines.
