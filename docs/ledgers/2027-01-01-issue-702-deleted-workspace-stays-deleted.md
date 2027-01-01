# Run ledger: a deleted workspace stays deleted

Request: issue #702 · Plan: `deleted-workspaces-and-closed-window-files-2026-12-31.md`

A window that still showed a workspace after another client had deleted it created the workspace again with its next save. After this run, a save creates a workspace only for an ID that the window has just allocated, and a manual save tells the user about the deletion.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Keep a deleted workspace out of the catalog and its edits in the window | done | pair · Orchestrate 1/2: 702 deleted workspace stays deleted | `fix(workspaces): keep a workspace deleted when a window still shows it` |
| 2. Keep Save & Exit in a deleted workspace | done | engineer · Orchestrate 702 follow-up: Save & Exit in a deleted workspace | `fix(workspaces): keep Save & Exit in a deleted workspace` |
| 3. Stack the branch on #716 | done | pair · Orchestrate 1/2: 702 deleted workspace stays deleted | the two commits above, rebased, and `fix(workspaces): notice a deletion that another save overtook` |

## 1. Keep a deleted workspace out of the catalog and its edits in the window

A base is the saved document this window's edits started from. The catalog is the runtime's list of workspaces.

- Decision: the branch starts at build 91 (`e0868117b`) instead of the plan's build 90. In `WorkspaceManagerViewModel.swift` the code that takes in the catalog moved four lines down and the save code one line down, with unchanged behavior. Source: the request.
- Decision: a save without a base creates a workspace only when it is the first `.createWorkspace` write of an ID in `workspaceIDsBeingCreated`. Checking the set alone isn't enough, because the set keeps an ID until the index is written, and an ordinary save could run in that time. Source: approved plan.
- Decision: the window records a deletion in `workspaceIDsDeletedElsewhere` when a newer catalog lacks the workspace's revisions. Item 3 extends this to a catalog of the same revision. An older catalog, or a document that can't be decoded, isn't a deletion. Source: approved plan.
- Decision: when a manual save fails without a base and nothing shows a deletion, the alert says that the workspace couldn't be saved and advises copying the edits. Saving again wouldn't help there. Source: approved plan.
- Known limit: if both attempts to create a workspace fail, a later save no longer creates it. This includes the Default workspace, which then has no saved version until the next launch. Source: approved plan.
- Known limit: when an older catalog drops the base of an existing workspace, saves fail until the next catalog brings it back. The old code sent a create instead. Source: approved plan.
- Evidence: `testSavingAfterDeletionKeepsPinnedEditsInTheWindowOnly` and the extended `testAWorkspaceThatCouldNotBeCreatedLeavesTheListWithTheNextChange`, one build with temporary switches:

  | Behavior in the build | Deletion test | Failed creation test |
  | --- | --- | --- |
  | This change | passes | passes |
  | Old create | 9 failures: no alert, the edit counts as saved, the workspace is back after a restart | 5 failures |
  | Old alert text | 1 failure | 1 failure |
  | A deletion forgotten with the next catalog | 1 failure | not run |

- Evidence: a throwaway test showed that an older catalog isn't reported as a deletion, and that a workspace created again with the same ID can be saved. No committed test covers the older catalog.
- Evidence: new workspaces behave the same with the new and the old create. A throwaway test created 80 of them, alternating between the two, and opened each one at once. With `saveState: false`, which `createAndActivateWorkspace` uses, all 20 of each version were refused, because the switch looks up the workspace in the runtime before its creation has arrived there. That is the same on `main`. With `saveState: true` none were. In a second throwaway test, the edits typed into six new workspaces reached their files with either version.
- Evidence: 18 suites that save workspaces or add them to a window directly, 545 tests without a failure, with lint and the app build. Two of these suites come from the plan. The others run too because any of them could have relied on the old create. None did.
- Decision: the new test also saves once more with an unexplained failure and checks the alert's advice. Until then only the text itself was tested, and not that the alert learns about the missing base. Source: a review finding.
- Not changed: errors from renaming, hiding and changing presets. Those commands change the window first and only print an error when the save fails, as before this change. A workspace without a base now reaches that path, where it used to be created again. Source: a review finding.
- Decision: the refactor review led to no change. It asked whether another path creates a workspace through an ordinary save. None does: both paths for the Default workspace send their create directly, and only tests turn a temporary workspace into a permanent one. Source: a check of the callers.
- Deferred: cleanups that don't change behavior. `explanation(for:isMissingBase:)` could choose the problem and the advice in one `switch`. The code that records deletions could move into its own method, together with the filter it must run before. `PromptEditSaveTests` could share one helper for deleting a workspace from another client. Source: a review finding.
- Not proven here: that the alert appears on screen. The tests see that it is published.

## 2. Keep Save & Exit in a deleted workspace

- Decision: **Save & Exit Workspace** in a deleted workspace shows the same alert as the other saves, and the window stays. Item 1 caused this loss: before it, the save created the workspace again and so kept the edits. Source: the request.
- Decision: `saveAndExitToFallback()` checks for the deletion before the switch begins. So nobody is asked to stop running agent sessions for an exit that then doesn't happen. Source: orchestrator judgment.
- Decision: the global shortcut had its own copy of the command and would have kept the loss. It now calls `saveAndExitToFallback()` like the menus. Its save before that call stays, because it also captures the window's state when nothing counts as unsaved. The refusal also covers **Exit Workspace** in the workspace picker and the exit button in the sidebar, because they call the same function. Source: orchestrator judgment.
- Evidence: `testSavingAfterDeletionKeepsPinnedEditsInTheWindowOnly` now also tries Save & Exit, without an edit and with text that is still being typed. It passes with this change. With the new check switched off in the same build, it has 11 failures, and the first is that the window left.
- Evidence: a throwaway test showed that Save & Exit in a normal workspace still saves the edit and leaves, by the menu's way and by the shortcut's.
- Evidence: the 18 suites of item 1 and four more that switch workspaces, 598 tests without a failure, with lint and the app build.
- Evidence: on `bac1fc876`, the base before item 3, the same 22 suites run 610 tests without a failure, with lint and the app build, because that base brings 12 more tests. The switch runs fail as before: 11 failures without the new check, and 12 in the deletion test and 5 in the failed creation test with the old create.
- Known limit: two other ways of leaving a deleted workspace lose its text without an alert. Before item 1 both kept it, because the next save created the workspace again. Measured with a throwaway test:

  | Way out | Right after | After the next change in the workspace list |
  | --- | --- | --- |
  | Switch to another workspace, with the picker's call | the window has left, and going back is refused | the workspace is gone, with all tabs and texts |
  | Unpin the tab | nothing changes | the window is on Default, and the text is gone |

  `manage_workspaces` `switch`, called through an MCP connection, loses the text like the picker. It also reports success and doesn't mention the deletion. The CLI uses the same tool and wasn't measured separately.
- Decision: the switch stays as it is, and only Save & Exit is refused. That command promises a save, and refusing it with the existing alert is the existing error path. Refusing every switch would leave only unpinning the tab and closing the window as ways out, and would refuse a switch that the CLI or an MCP client asks for. Letting a second attempt through needs new state. A question before leaving gets its own issue. Source: the request.
- Decision: unpinning stays as it is too. The measurement showed this loss only after the decision on the switch, and it belongs to the same issue. Source: orchestrator judgment.
- Known limit: the workspace picker doesn't list the Default workspace. So a user who has no other workspace gets out of a deleted one only by creating one, closing the window or unpinning the tab. Source: orchestrator judgment.
- Known limit: a deletion that the window hears of only while Save & Exit is already leaving still loses the text silently. Preventing that needs a check in the code that all switches share. Source: a review finding.
- Deferred: cleanups that don't change behavior. `saveAndExitToFallback()` could return the text that the alert shows instead of building it again, and the test could count the alerts of each step instead of a running total. Source: a review finding.
- Not proven here: that the keyboard shortcut and the menus show the alert on screen.

## 3. Stack the branch on #716

#716 shows a banner while the runtime can't trust a workspace's file or the workspace list, advises copying in the alerts, and asks before a close or a quit loses edits. Both changes touch the alert texts and the code that takes in the catalog.

- Decision: the branch is stacked on #716. A deleted workspace gets this change's alert and its refusal of **Save & Exit**. A read-only workspace gets #716's banner, advice and questions. Source: the request.
- Decision: a damaged workspace list makes every workspace read-only, also a deleted one. The alert still says that it was deleted, because a repaired list doesn't bring it back. Source: orchestrator judgment.
- Decision: a read-only workspace without a base keeps #716's reason, and its advice names switching, closing and quitting, because none of these stops for edits without a base. Source: orchestrator judgment, and a review finding for quitting.
- Decision: #716's banner also appears for a deleted workspace while the list is read-only. It says that new text won't be saved, which is true there, and its code is unchanged. Source: orchestrator judgment.
- Decision: a catalog of the same revision as the base now also shows a deletion, if the workspace's revisions are gone. Another save can move the base to the deletion's revision before the window hears of it. The window then didn't know of the deletion, and **Save & Exit** left and lost the text. Source: a review finding.
- Known limit: a catalog published just before a creation finishes can have the new revision without the new workspace. The window then takes the workspace for deleted until it takes in the next catalog. The review found no way in the app that keeps this mark longer, so there is no extra guard. Source: orchestrator judgment, and the review.
- Known limit: #716's question before a close or a quit doesn't cover a deleted workspace. It compares the edits with the base, and a deleted workspace has none. Source: the code.
- Evidence: a damaged list can't look like a deletion. The runtime then changes only the list's health, and it drops a workspace only for a recorded deletion (`DomainWorkspaceContextAuthority`, `reloadExternalChanges`, `refreshFromJournal` and the delete command).
- Evidence: on the stacked branch, 24 suites of both changes run 632 tests without a failure, with lint and the app build. `testSaveAndExitStaysAfterADeletionThatAnotherSaveOvertook` is new, and the deletion test of item 1 now also damages the workspace list and checks both alerts.
- Decision: the refactor review led to one change. The function that builds the alert text is private to its file again, as in #716, so a check in the failed creation test that called it directly is gone. Both sentences are checked through real alerts elsewhere. Source: refactor review.
- Known gap: no test checks that an unexplained failure with a base still advises saving again. A wrong advice there loses no text. Source: orchestrator judgment.
- Evidence: after the 632 tests, only a comment, that access and that check changed. `PromptEditSaveTests`, with 66 tests, lint and the app build passed again on the final text.
- Evidence: one build with temporary switches. Each switch takes out one rule, and the test named for it fails:

  | Behavior in the build | Test | Result |
  | --- | --- | --- |
  | This branch | all three tests | pass |
  | **Save & Exit** not refused | deletion test | 13 failures |
  | The read-only text wins over the deletion | deletion test | 1 failure |
  | #716's advice without switching, when the base is missing | deletion test | 1 failure |
  | Only a catalog of a higher revision shows a deletion | the new test | 3 failures: the window left, without an alert |
  | Old create of item 1 | deletion test, failed creation test | 14 and 3 failures |

- Not changed: a deleted workspace's alert doesn't mention quitting, although a quit loses the edits too. Its sentence is the approved wording of item 1. Source: refactor review.
- Deferred: #716's log line calls every refused save a manual save, so it now also says that for **Save & Exit**. The reason in the same line, `workspace_deleted`, tells what happened. Source: refactor review.
- Not built here: a question before a switch, an unpin, a close or a quit leaves a deleted workspace. It gets its own issue on top of this stack. Source: the request.
