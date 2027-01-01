# Run ledger: the first message and archived drafts

Request: #735 and #650 · Plan: `first-message-and-archived-drafts-2026-12-31.md`

Keep the first message of a chat when I confirm a workspace switch or a window close while **New worktree** is still creating the worktree. Make a draft that I archive from a tab without a chat restorable once from **Archived Sessions**, also after a restart.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Keep the first message of a new worktree chat (#735) | done | pair · Orchestrate 1/2: keep the first message of a New worktree chat | `fix(agent-mode): keep the first message when a switch or close ends its send` |
| 2. Archive a draft from a tab without a chat (#650) | done | pair · Orchestrate 2/2: archive a draft from a tab without a chat | `fix(agent-mode): keep the draft of an archived tab that has no chat` |

## Base

The plan was written against build 90 (`5240655f0`). The run started from build 91 (`e0868117b`), which had moved some of the code the plan names:

| Code | Build 90 | Build 91 |
| --- | --- | --- |
| First send in `executeComposerSubmitAttempt` in `AgentModeViewModel.swift` | from line 17260 | from line 17258 |
| `preflightComposeTabsRemoval` in `AgentModeViewModel.swift` | from line 16070 | from line 16071 |
| `removeComposeTabs` in `PromptViewModel.swift` | archive part from line 4256 | rewritten for #734, from line 4101 |
| Fixture and archive tests in `AgentTranscriptRestorationBindingTests.swift` | lines 1950 to 4753 | about 500 lines further down |

`AgentTabSession.swift`, `AgentModeViewModel+DraftsAttachments.swift`, `AgentModeViewModel+ComposerUI.swift` and `WindowStateComposition.swift` hadn't changed. On the unchanged base, `AgentTranscriptRestorationBindingTests` (restoration), `AgentComposerSubmissionAttemptTests` (composer) and `WindowCloseCoordinatorPolicyTests` (window close) passed: 140 tests, no failures.

Build 92 (`bac1fc876`) landed before the run ended, so I moved both commits onto it. Neither needed a change. On that base, the suites passed again for each commit: 144 tests for #735 and 203 for #650, no failures.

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

## 2. Archive a draft from a tab without a chat (#650)

- Decision: when I archive a tab that holds a draft and has no chat, the tab gets a chat of its own first, and the draft is saved in it. A draft is a text, an image or a tagged file. Blank text or a chosen workflow alone isn't one, so unused tabs still leave no chat and no file. Source: approved plan.
- Decision: the link is made before the archive command collects the related chats, not inside the preflight (`preflightComposeTabsRemoval`, which makes the required saves) as the plan has it. Since #734 the command compares those chats before and after the preflight, so a link made in between would refuse every such archive. The comparison stays as strict as it was. Source: orchestrator judgment, because build 91 changed the code the plan was written against.
- Decision: at its end, the preflight refuses the archive if a tab still holds a draft without a link. All tabs then stay open with what they hold, and archiving again uses the same chat. Source: approved plan.
- Decision: the plan's check for a saved file at that point isn't there. After the link, a save is skipped only if the draft is already saved, or if the chat isn't loaded, which the preflight already refuses. Source: orchestrator judgment.
- Decision: the archive of a draft from a tab without a chat is refused, with the reason, if the tab's sidebar row shows an earlier chat. With a new link, no list would show that chat any more. It's also refused while the sidebar's list loads, because such a chat can still be missing from it. Source: orchestrator judgment and a review finding.
- Decision: a tab that lost the link to its chat gets it back, unless another tab has that chat by now. Source: approved plan for the retry, and a review finding for the exception.
- Evidence: on the old code the first four regressions failed with 12 failures, among them "The archived tab has no chat, so its message is lost". Each of these parts makes a regression fail when it's taken out: the link before the chats are collected, the refusal at the end, the rules for an earlier chat and for a loading list, the repaired link, the check for blank text, the refresh that ends the loading state of a shown tab after the link, and the record of the text that the editor already stored, without which the draft comes back twice.
- Evidence: after the refactor, the restoration, composer, window close, sidebar and title bar suites passed: 203 tests, no failures. Format, lint and the product build passed too.
- Review: two rounds with two reviewers. The first found the loading list and the chat that another tab took over. One reviewer still asks for one change that I turned down: if a second draft is edited while the first one is saved, both tabs close. The second one's own save writes the newest text, so nothing is lost, and tabs with a chat do the same.
- Limits: the sidebar doesn't offer **Archive** for a tab without a chat, unless its row shows an earlier one, so **Cmd-W** is the way to archive its draft. Three checks have no test. Throwaway runs showed two of them: a chat that another tab took over, and a first send that is still running. The third is an app that runs with chat saving switched off, which only a launch argument sets. This run didn't check a real restart of the app.
- Refactor: one test helper now holds the checks that a message box comes back whole and once. The tests name the message of each refusal that this change adds. The rule that a tab with a session ignores the tab's stored text is written out. The follow-up review found nothing that changes the result.
- Turned down in the refactor review: one shared condition for the three checks around the link, because the refusal needs another answer than the link does. Also three more test helpers and a rename of "draft", because they only make the diff larger.
