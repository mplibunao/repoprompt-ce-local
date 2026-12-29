# Run ledger: a picked model is saved

Request: #453 · Plan: `p5-models.md`, a local working file · Builds on [#649](2026-12-29-issue-649-one-live-copy.md)

A provider, model or effort picked in a saved chat was lost if nothing else changed in the chat before it was opened again. This run saves every pick, by me or by an agent.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| A pick is saved, and an unloaded chat takes none (#453) | done | none, written by the builder | `fix(agent-mode): save the model I pick for a chat` |

## Decisions

- Decision: one function, `savePick`, marks the chat as changed and schedules its save. The three setters and `mcpConfigureSession` call it. The app's own changes to a selection (a load, a tab switch, a disconnected provider, "Default" filled in) don't, so none of them rewrites a file by itself. Source: approved plan.
- Decision: `mcpConfigureSession` saves if the call named a provider, model or effort, even if the chat has that selection already. A chat from `create_session` has no file yet and would lose its model at a relaunch. A `resume_session` that names nothing saves nothing. Source: approved plan.
- Decision: this waited for #649. A pick writes the whole chat, so with a copy in two windows, a pick in the older one could have replaced newer messages. Source: approved plan.
- Decision: a chat that isn't loaded refuses a pick, and its menus are disabled. The load would undo the pick, or the pick would be saved over a chat that isn't there. Source: approved plan.
- Decision: the check is `canBeSaved` and not the plan's `isSavedChatLoaded`, which #649 made false also while another window takes the chat. A pick in that moment isn't lost, because the hand-over saves until the file has everything. Source: builder's judgment.
- Decision: the setter no longer replaces a picked model that the list doesn't have. With picks saved, the default would have gone into the file as if it had been picked. A run that can't use the model says so. Source: approved plan.
- Decision: if a chat refuses another provider, `selectAgentAndModel` stops. Before, the other provider's model went on to the setter, and only the check that is now gone turned it into a default. Source: builder's judgment.
- Decision: no test for a pick that moves to another window. A chat that moves is saved by the same rule as any other, and the tests check that a pick makes the chat need a save. The pick planned for `testAChatTakesItsUnsentMessageAndSettingsAlong` was left out, because that chat is saved anyway for its unsent text. Source: builder's judgment.
- Decision: an agent's call that names no provider, model or effort leaves the chat's own alone. Before, it worked out the Codex effort again from the last one used on the model, and a save that was still waiting for an earlier call wrote the result. Source: review.
- Decision: resuming a chat through `agent_manage` doesn't change who created it. Source: review.
- Evidence: one new test makes eight kinds of picks, waits for the save and reads the chat's file: a provider, a model, a model that left the list, a Codex effort and a Claude effort in the composer, and a model, an effort and a new chat's model by an agent. A second one covers the refused provider, and the existing test with a held load now covers the refused picks, the disabled menus and that opening a chat marks nothing. Eight runs, each without one part of the change, each fail in the matching test. Without the mark, all eight picks are missing from the file. All 1,340 tests in 67 suites pass, as do lint and the `RepoPrompt` build.
- Evidence: in two of those eight runs, the pick test also failed for "a model". It read the file too early, because a Claude effort pick schedules the saves of all Claude chats again. The test now waits for the chat's latest save: 40 of 40 repeats pass, against 37 of 40 before. Only the test changed, and its suite of 81 tests passes again.
- Evidence: after the two changes from the review, 518 tests in the 18 suites on agents' calls, saved chats and Codex pass, as do lint and the `RepoPrompt` build. The other suites ran before those changes. Two new tests cover them, and each fails without its change. Without the first, the chat's file has the effort High instead of Persistent.
- Evidence: one test resumes a saved chat through `agent_manage` with a model. The other tests for an agent's pick call `mcpConfigureSession` directly.
- Review: DeepSeek found nothing to fix. Its notes are limits in the pull request: a failed `resume_session` or `create_session` can leave a selection or an empty chat file behind, the tooltip after a Retry, and any model name for Codex.
- Review: Astra found two things to fix in calls that resume a chat, which are the last two decisions above. Its notes are a check of a full reopen together with #422, which is in the live check, and a late click in an open Claude effort menu, which is a limit in the pull request and the same on `main`.
- Deferred: the Claude effort belongs to the model and not to the chat, which is #689.
- Deferred: the live check in the debug app.
