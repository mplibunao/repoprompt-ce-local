# Run ledger: the first message and archived drafts

Request: #735 and #650 · Plan: `first-message-and-archived-drafts-2026-12-31.md`

Keep the first message of a chat when I confirm a workspace switch or a window close while **New worktree** is still creating the worktree. Make a draft that I archive from a tab without a chat restorable once from **Archived Sessions**, also after a restart.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Keep the first message of a new worktree chat (#735) | done | pair · Orchestrate 1/2: keep the first message of a New worktree chat | `fix(agent-mode): keep the first message when a switch or close ends its send` |
| 2. Archive a draft from a tab without a chat (#650) | pending | | |

## Base

The plan was written against build 90 (`5240655f0`). The run started from build 91 (`e0868117b`), which had moved some of the code the plan names:

| Code | Build 90 | Build 91 |
| --- | --- | --- |
| First send in `executeComposerSubmitAttempt` in `AgentModeViewModel.swift` | from line 17260 | from line 17258 |
| `preflightComposeTabsRemoval` in `AgentModeViewModel.swift` | from line 16070 | from line 16071 |
| `removeComposeTabs` in `PromptViewModel.swift` | archive part from line 4256 | rewritten for #734, from line 4101 |
| Fixture and archive tests in `AgentTranscriptRestorationBindingTests.swift` | lines 1950 to 4753 | about 500 lines further down |

`AgentTabSession.swift`, `AgentModeViewModel+DraftsAttachments.swift`, `AgentModeViewModel+ComposerUI.swift` and `WindowStateComposition.swift` hadn't changed. On the unchanged base, `AgentTranscriptRestorationBindingTests` (restoration), `AgentComposerSubmissionAttemptTests` (composer) and `WindowCloseCoordinatorPolicyTests` (window close) passed: 140 tests, no failures.

Build 92 (`bac1fc876`) landed before the run ended, so I moved the commit for #735 onto it. It didn't need a change. On that base, its suites passed again: 144 tests, no failures.

## 1. Keep the first message of a new worktree chat (#735)

- Decision: when I confirm a switch or a close, the message goes back to the tab I typed it in, and that tab gets a chat of its own, so that the message is saved. The new chat's tab loses only what the send copied there. Source: approved plan.
- Decision: the send is withdrawn at the confirmation, before the workspace is saved, and not by the cancellation that follows. A Git error between the two would end the send first, and the message would have no chat to be saved in. Source: approved plan.
- Decision: the sent text is put back above other text in the original tab unless the draft still starts or ends with it, with whitespace next to it. Without the whitespace rule, "yes" would be lost once the draft reads "yesterday's plan". Source: orchestrator judgment.
- Decision: if the original tab was closed or got a chat meanwhile, the send ends as any refused send does. Source: approved plan.
- Decision: quitting the app, sends into the local checkout or an existing worktree, and tabs that already have a chat behave as before. Source: approved plan.
- Evidence: on the old code both regressions failed with 6 failures, among them "The tab has no chat, so its message is lost". Without each of five protections, the same tests fail again: the withdrawal (9 failures), the skipped cleanup after it (2), the check for a newer workflow choice (2), the text rule (3), and the check that the switch was approved (3).
- The checkout that was being created stays on disk. It's listed by branch and path under **Existing worktrees**. The list doesn't say which send created it.
- Evidence: after the refactor, the restoration, composer and window close suites passed: 144 tests, no failures. Format, lint and the product build passed too.
- Review: two rounds with two reviewers. Neither found a lost message or an extra turn. Left as it is, because build 91 does the same: a turn that starts between the sheet's button and the start of the close keeps its text in the new chat, and a draft with an attachment and only blank text comes back without the blanks.
- Limits: the tests don't use a real window or real Git, and they don't write the workspace file. This run didn't check them in a running app.
- Refactor: the rule for the sent text moved out of the view model and has a table test with four cases. One regression became a switch test and a close test. The switch test now also checks that the original tab has its chat and that the send has ended before the switch goes on.
- Turned down in the refactor review: a shared check for "same session and binding", because it touches distant parts of a file that other branches change. Also a new method on the switch session providers in place of the handler, because it adds code for the same behavior.
- Left as optional: the two close tests could share one window teardown with the fixture, `withdrawFirstWorktreeSends` could loop over the sessions without copying them into an array first, and the send could clear its record by its own ID. The follow-up review found nothing that changes the result.
