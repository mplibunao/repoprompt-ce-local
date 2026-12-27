# Run ledger: the last prompt edit is saved at quit

Request: issue #494 · Plan: `494-save-prompt-edits-on-quit-2026-12-26.md`, section B

Text typed right before a quit was lost, because no quit step saved a workspace. The run makes the quit save the open workspaces, for at most 3 seconds. It builds on the change for #524, which `docs/ledgers/2026-12-26-issue-524-ordinary-save-keeps-typed-prompt.md` records, and uses its terms. The text under each item is the current state, also where a later item changed it.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Quit saves the open workspaces within the limit | done | pair (Claude Opus 5.6) | `fix(workspaces): save the last prompt edit at quit` |
| 2. Ledger and checks | done | orchestrator | the same commit |
| 3. Fixes from the review of the finished change | done | pair (Claude Opus 5.6) | `fix(workspaces): keep the last edit when another window saves` |
| 4. A window recognizes its own writes by the document | done | pair (Claude Opus 5.6), orchestrator | `fix(workspaces): recognize a window's own writes by their digest` |
| 5. The digests of running writes and of deleted workspaces | done | orchestrator | `fix(workspaces): remember a window's write until it has ended` |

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
- Decision: only a save that gave up is repeated, not one that was rejected for a conflict. After a conflict the window already has the other window's newer revision, so a repeat would write its older text over it. `testACloseSaveLeavesNewerTextFromAnotherWindowAlone` covers it. Source: orchestrator judgment.
- Decision: no repeat during a workspace switch or a refresh. Both run a save of their own that isn't queued, and a repeat beside it could write an older document over a newer one. Source: review finding.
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
  | Closing keeps the running saves | row "the window disappears before the quit", and `testAClosingWindowWaitsForASaveThatARecoveryCanceled` | the window is gone before its saves have ended |
  | Teardown waits for the saves | row "the window disappears before the quit" | the window is gone, and the file has `First` |
  | A save waits for the earlier ones | row "the window disappears before the quit", `testABlockedSaveDoesNotHoldUpTheQuit`, `testAWaitingSaveDoesNotStartAfterTheQuitsDeadline`, and row "the timer, then command S" | `held` in the file and after a relaunch |
  | The queued working commit is canceled before the wait | rows "the window disappears before the quit" and "the timer, then command S" | `held` after a relaunch |
  | The timer's conditions at quit, and only the one for two windows | `testQuitLeavesAWorkspaceAloneThatTheTimerWouldSkip`, row "two windows show the workspace" | the file and the journal changed |
  | The limit | `testABlockedSaveDoesNotHoldUpTheQuit` | the quit never went on |
  | The cancel after the limit | the same test | the file changed after the quit went on |
  | No timer tick and no ordinary save during a quit | `testNoSaveStartsAfterTheQuitsWaitHasEndedEarly`, one row each | the file and the journal changed |
  | The repeat at quit | row "typed in the same turn" | `First`, not `newest` |
  | The repeat in a closing window | row "the close save gives up before the quit" | `First`, not `newest` |
  | The repeat only after giving up | `testACloseSaveLeavesNewerTextFromAnotherWindowAlone` | the other window's `newer` was overwritten |

- Evidence: the first version of this item had five conditions without a test of their own. They have one now, listed under item 3. A rule came out of that: a protection stays only if a test fails without it.
- Evidence: `PromptEditSaveTests` (14), `AgentAdmissionRecoveryTests` (40), `WindowLaunchRestoreTests` (15), `ContextBuilderGracefulShutdownTests` (14) and `AppTerminationSignalRoutingTests` (3) pass. `make dev-lint` passes.

### Where the code differed from the plan

- The plan counted on one version move for a typed edit. The change for #524 stores the edit earlier and counts that as a move of its own, so there are up to three. That is why the repeat is needed.
- The change for #524 stores a pending edit with `storePendingPromptEdit()`, which also passes the text to the runs of its tab. The quit uses that function as it is and has no path of its own.
- The plan expected the runtime to reject a save that overlaps a newer one. Often it doesn't, because the window learns the new revision in time. The damage is then that the older save brings its text back. The order of the saves prevents both.
- When the quit comes before the window disappears, no text is lost even if closing cancels the running saves. The damage shows only when the window disappears first.

### Not fixed

- **Two windows on one workspace**, as described in the guarantee (#493).
- **A quit during a workspace switch or a refresh.** The timer's conditions skip the window. A queued save that gives up during a switch isn't repeated either, and the old workspace gets no further tick. In a probe the repeat kept the text in three of four such switches, but it would run beside the switch's own save. The condition is checked once, so a switch or a refresh that starts during the repeat can still overlap with it. A refresh that starts during the quit's wait cancels the save at quit.
- **A closed window whose close save failed before the quit.** It gets no save at quit. After a conflict, the window already has the other window's revision, so another save would write older text over newer text. The window doesn't record why its close save failed, and the check for two windows doesn't count a closed one, so there is no small safe version.
- **An update install.** The updater can start the quit from a main-queue callback, where no main-actor task runs. That is #72.
- **A file that another program replaced.** A save overwrites it when the runtime hasn't noticed the change yet, now also at a quit (#523).
- **A crash or a forced quit** still loses up to 30 seconds of typing.
- **Saves that don't go through the queue** still overlap with the others, for example a rename, a refresh, or the save at the end of a Context Builder run (#491). A working commit that is already writing when a newer one replaces it belongs here too: the next save doesn't wait for it. In a throwaway test that made a working commit overlap with a running save, the save at quit was refused in three of ten rounds, and the old text was back after a relaunch.
- **A quit within about 30 seconds of a launch** rewrites the file once with new dates, because a window that hasn't saved yet has no saved version.

### Effect on known problems

- Recovery after a failed agent start can drop text that isn't saved yet (#566). That is slightly easier to reach now: while a save waits, its text isn't in the journal, so a recovery at that moment can drop it. I read this in the code.
- The second `Default` workspace after a relaunch (#567) and the silent **Save Workspace** (#568) aren't affected.

## 2. Ledger and checks

- Evidence: the commit preflight passes. The result of the full `pr-ready` check is in the pull request description.
- Size of the whole change: 201 added and 58 removed lines of source, where the plan expected about 92 added. Item 1 alone has 111. The difference to the plan is the repeat and the log line for a failed save. Items 3 to 5 came from reviews. The tests have 697 added lines, where the plan expected about 250.
- Not run: the live checks. They are in the pull request description. No test covers the call in `applicationShouldTerminate`, so only they do.
- Refactor pass: three suggestions, none taken. Merging the timer's save handle into the list of queued saves would remove about three lines, but it needs a new structure for the entries and touches the recovery code. The other two, a rename and a shared helper for stopping the timer, don't remove any lines.

## 3. Fixes from the review of the finished change

- Decision: when a change in another workspace brings back a prompt that this window itself sent, the stored prompt stays. Each window reads all workspaces again when another one is saved. That snapshot can hold this window's own write before the window has handled the write's event. The window then replaced a newer edit with its own older text, and the next save wrote the older text. Any other text comes from outside and is taken. Item 4 describes how the window tells them apart. The reload of the workspace list uses the same check. Source: review finding.
- Evidence: this loss doesn't need a quit. In a throwaway test on `7645ac2d8`, the state after #524, an ordinary save put the older text into the editor and the file. From reading the code, the state before #524 (`de3ef6e12`) loses the text the same way in a tab with a Context Builder session, which every tab has once it has changed.
- Decision: remembering only the last write isn't enough. In a throwaway test with a busy runtime, a second write began before the first one's event was handled, and the tab went back to the older text in 10 of 20 rounds with a queued save and in 14 of 20 with a refresh's working commit. With all writes under way it was none. Remembering sent texts without an end would ignore a real change back to an earlier text. Source: review finding.
- Decision: a recovery after a failed agent start leaves the saves it cancels in the list until they have ended, so a closing window and a quit still wait for one that is already writing. Source: review finding.
- Decision: no ordinary save starts once the app terminates. One check is in `pollAndSaveState`, before the capture. The other is in `scheduleSave`, because `updatePromptText` and `updateSelectedMetaPromptIDs` call that directly. Nothing in the app calls those two today. Source: review finding.
- Decision: the quit has one deadline on a monotonic clock, set as its first statement. No waiting save and no repeat starts after it, also when the quit is late to cancel them. No test shows that it is the first statement. Source: review finding.
- Decision: a canceled save has no check of its own, neither after its wait nor before the repeat. After the wait, the deadline and the save's own checks cover it. Before the repeat, nothing can cancel the save, because nothing is awaited between giving up and the repeat. Source: orchestrator judgment.
- Decision: the test helpers count the version's moves from before an edit, so they can't miss one on a busy machine. The tests for the order of saves check the state of the queue, where they waited 600 ms for a write before. Source: review finding.
- Evidence: each protection of this item was switched off once, and at least one test failed each time. The older ones in the table under item 1 were run again with this version.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | A recovery leaves the saves in the list | `testAClosingWindowWaitsForASaveThatARecoveryCanceled` | the teardown doesn't wait |
  | The deadline after the wait | `testAWaitingSaveDoesNotStartAfterTheQuitsDeadline` | a save started |
  | The deadline before the repeat | `testASaveThatGaveUpIsNotRepeated`, row "the quit's deadline has passed" | the save was repeated |
  | The quit's timer fires at the deadline | `testABlockedSaveDoesNotHoldUpTheQuit` | the quit took 4.2 seconds, where the test allows 1 |
  | The timer skips a tick while a save runs | `testSavesOfOneWorkspaceRunInOrder`, row "command S, then the timer" | a second save ran |
  | The limit cancels a queued working commit | `testTheEndOfTheQuitsWaitCancelsAQueuedWorkingCommit` | the journal changed |
  | No repeat during a switch, and none during a refresh | `testASaveThatGaveUpIsNotRepeated`, one row each | the save was repeated |
  | No repeat while the timer runs | its row "the window's timer runs" | the same |

- Declined: the writes of a recovery aren't remembered. What a recovery keeps and drops is #566.
- Not remembered: the saves that clean up duplicate workspaces or restore a merged one.

## 4. A window recognizes its own writes by the document

- Decision: a window recognizes its own write by the digest of the document it sent. Only in such a document does it keep its stored prompts. Before, it compared the text of each tab, and that could ignore a real change: while a save with `Second` is held, another window writes `newer` and then a different document in which the tab has `Second` again. The window took that for its own write and kept `newer`. The digest is taken from the bytes that are sent, because encoding the same workspace again can give different bytes. Source: review finding.
- Decision: the revision isn't part of the comparison. When two writes of a window overlap in the runtime, both are meant for the same revision, and the second one lands at a later one. In a test, comparing the revision too lost the newest text there. Without it, a document from outside can match only when it is byte for byte what the window sent. That takes another program that copies a published document, writes something else, and restores the copy while the window still has the digest. The window then keeps its newer prompts, and its next save replaces the copy. I accept that limit. Source: orchestrator judgment, confirmed in the review.
- Decision: the revision decides how long a digest is remembered. The window forgets the digests that were meant for a revision before the one it has handled, both when it reads all workspaces and at its own events, so a missed event leaves nothing behind for long. The document it has just handled stays, because the event and the reload of the workspace list can each bring it. Source: review finding.
- Decision: a write that throws leaves nothing to remember. Encoding is the only step that can throw, and the digest is recorded after it. A write that fails later keeps its entry, because the runtime can have taken the document. Source: review finding.
- Effect: a save whose file write fails after its document reached the runtime no longer brings its older text back. Before this item it could, when another window saved at that moment.
- What can stay: one digest for each attempt while the runtime refuses every write, until the window has handled a revision after the one the attempt was meant for. Item 5 lists what can stay after a deletion. A digest needs about a hundred bytes and has no effect without the document that belongs to it.
- Evidence: each protection of this item was switched off once, and at least one test failed each time.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | A save is reported | `testASaveInAnotherWindowKeepsTheLastEdit`, rows "during a save" and "the next write has begun", `testAFailedSaveDoesNotBringItsTextBack`, and `testAWindowForgetsItsOlderWrites` | `held`, not `newest`, and in the last test no digest |
  | A working commit is reported | `testASaveInAnotherWindowKeepsTheLastEdit`, rows "during a working commit" and "the next write has landed after it" | the text before the last edit |
  | A new workspace is reported | `testANewWorkspaceKeepsTextTypedBeforeItIsCreated` | an empty prompt, not `typed` |
  | The digest is compared | `testTypedTextReachesItsOwnTab`, both rows "another window brings back …" | the tab never gets the text from outside |
  | The revision isn't compared | `testASaveInAnotherWindowKeepsTheLastEdit`, rows "the next write has landed after it" and "… before it" | the text before the last edit |
  | Older digests are forgotten, when the window reads all workspaces and at its own events | `testAWindowForgetsItsOlderWrites`, for each of the two | the older digests stay |
  | The handled document stays | `testASaveInAnotherWindowKeepsTheLastEdit`, row "the next write has landed after it" | the text before the last edit |
  | The digest is recorded after the encoding | `testAWindowForgetsItsOlderWrites` | a digest stays after a write that can't be encoded |
  | The check in `scheduleSave` | `testNoSaveStartsAfterTheQuitsWaitHasEndedEarly`, row "a changed prompt selection" | the file and the journal changed |

- Evidence: on the version before this item, `testAFailedSaveDoesNotBringItsTextBack` and the row "another window brings back a saving window's text" fail too.
- Decision: the tests for the limit, the deadline and the queued working commit were rewritten to wait for a signal, where one counted on a single turn of the main queue. I switched off what they cover again, and each one failed. Source: review finding.
- Evidence: `PromptEditSaveTests` (17), `AgentAdmissionRecoveryTests` (40) and `WorkspaceDuplicateCleanupTests` (8) pass. The last independent review pass has no open finding in the source.
- Decision: the helper that opens a test window also unloads its folders after the teardown. A closing window leaves them loaded, and each one holds a file watcher. `PromptEditSaveTests` left 80 watchers running, and the full check then failed in later suites, because the test process couldn't start any more. Now it leaves 4, from the rows where the window itself is gone before the test ends. Source: failed full check.

## 5. The digests of running writes and of deleted workspaces

- Decision: a digest stays until the write that recorded it has ended, whatever the window handles in between. A save writes the journal first and the file second. When a working commit overtakes it in between, the runtime puts the save's document back at a third revision before it writes the file. The window had forgotten that digest by then, so the save's older text replaced the newest one in the tab, in the file and after a relaunch. Source: review finding.
- What stays as it is: the save still writes its older text to the file, whichever of the two writes lands first (#491). The editor keeps the newest text, and the next save or the save at quit writes it. Source: throwaway test that read the file before the quit.
- Decision: the bridge forgets the digests of a workspace that it had from the runtime and no longer finds in its snapshot. It looks at every event except those of the window's own commits and saves, so a deletion without an event of its own is noticed at the next one from outside. A new workspace that still waits to be created was never in a snapshot, so it isn't affected. A digest whose write is running stays, because that write can create the workspace again. Source: review finding.
- What can stay after a deletion. I accept these as a limit, because such a digest matters only when a workspace with the same ID is created again and then gets an exact copy of the old document. The window then keeps its newer prompts. Source: review finding.
  - The digest of a write that was still running at the deletion. Nothing looks at it again when that write ends, so it can stay for the rest of the session.
  - The digests of a workspace whose deletion the window learned from a reload of the workspace list. The reload doesn't forget them. The bridge does at the next event it looks at, which is usually the deletion's own. In a throwaway test the digest was still there after the reload and gone after the event, in all eight rounds.
  - The digests of a workspace that another client deletes and creates again with the same ID before the bridge looks.
- Evidence: each protection of this item was switched off once, and at least one test failed each time. The rows of the table under item 4 that use the row "the next write has landed after it" were run again, because that row changed.

  | Switched off | What failed | What it showed |
  | --- | --- | --- |
  | A digest stays while its write runs | `testASaveInAnotherWindowKeepsTheLastEdit`, row "the next write has landed after it" | the save's text in the tab, in the file and after a relaunch |
  | A finished save's digest can be forgotten | `testAWindowForgetsItsOlderWrites` and `testAWindowForgetsTheFinishedWritesOfADeletedWorkspace` | the older digests stay |
  | A finished working commit's digest can be forgotten | `testAWindowForgetsItsOlderWrites` | the older digests stay |
  | A deletion drops the digests of finished writes | `testAWindowForgetsTheFinishedWritesOfADeletedWorkspace` | two digests are left, and the text from outside never arrives |
  | A deletion spares the digest of a running write | `testAWindowForgetsTheFinishedWritesOfADeletedWorkspace` | no digest is left |

- Evidence: `PromptEditSaveTests` (18) pass. The review found no blocker. What it found about digests that stay after a deletion is the limit above.
