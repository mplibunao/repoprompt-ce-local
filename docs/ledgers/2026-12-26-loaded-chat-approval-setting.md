# Run ledger: loaded chats and their approval setting

Request: none · Plan: none, each item was specified directly

Each chat has an Auto Edit setting. The chat's session and `ApplyEditsApprovalStore` both hold it. This run keeps the two in agreement.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. A loaded chat's setting | done | pair · Orchestrate 1/1: edits use the loaded chat's setting | `fix(agent-mode): use a loaded chat's approval setting for its edits` |
| 2. The setting a first send copies | done | pair · Orchestrate 2/2: a first send's setting reaches the store | `fix(agent-mode): store the approval setting a first send copies` |
| 3. The setting a handoff copies | done | pair · Orchestrate: approval setting, review fixes | `fix(agent-mode): hand off a chat with the user's own approval setting` |
| 4. The setting a save writes | done | pair · Orchestrate: approval setting, review fixes | `fix(agent-mode): save the user's own approval setting during MCP control` |
| 5. A setting chosen during a load | done | pair · Orchestrate: approval setting, review fixes | `fix(agent-mode): keep an approval setting chosen while a chat loads` |
| 6. Input in the new chat of a refused first send | done | pair · Orchestrate: approval setting, review fixes | `fix(agent-mode): keep new input when a first send is refused` |

## 1. A loaded chat's setting

- Decision: a load writes the session's setting to the store and waits for that write before it returns. The revision check before the file is applied is unchanged. Source: user.
- Decision: opening a chat through a link checks that the tab still has the same session once the load returns. Source: review finding.
- Evidence: `testLoadedChatAutoEditSettingReachesTheApprovalStoreAndAUserChangeReplacesIt` and `testLoadUnderMCPControlKeepsAutoEditOnAndControlRestoresTheSavedSetting` in `AgentTranscriptRestorationBindingTests`.

## 2. The setting a first send copies

- Decision: a first send from a tab without a chat writes the copied setting to the store for the new tab, and waits for that write before it submits the message. The global default doesn't change. Source: user.
- Evidence: `testFirstSendStoresTheCopiedAutoEditSettingForTheNewChat` in `AgentComposerSubmissionAttemptTests`.

## 3. The setting a handoff copies

- Decision: the session has one property for the user's own setting, `userAutoEditEnabled`. While MCP control forces Auto Edit on, it reads and writes the value that control restores. Handoffs, loads, and saves use it. Source: review finding.
- Decision: a handoff writes the new chat's setting to the store and waits for that write before it switches to the new tab. Source: review finding.
- Evidence: `testHandoffUnderMCPControlGivesTheNewChatTheUsersOwnAutoEditSetting` in `AgentTranscriptRestorationBindingTests`.

## 4. The setting a save writes

- Decision: the chat's file and its sidebar entry take the user's own setting. Source: review finding.
- Evidence: `testSaveUnderMCPControlWritesTheUsersOwnAutoEditSetting` in `AgentTranscriptRestorationBindingTests`.

## 5. A setting chosen during a load

- Decision: the session records a switch the user makes while its chat loads. The load applies the recorded switch, and schedules a save when it differs from the file. Linking the session to another chat clears the record. Source: review finding.
- Decision: a change of the setting doesn't schedule a save while the chat loads, because the session has no rows yet. When the chat turns out to have no file, the switch is saved to its first one. Source: review finding.
- Evidence: `testAutoEditSwitchWhileTheChatLoadsIsTheSettingTheChatKeeps` and `testAutoEditSwitchDuringTheLookupOfAChatWithoutAFileIsSaved` in `AgentTranscriptRestorationBindingTests`.

## 6. Input in the new chat of a refused first send

- Decision: a refused first send removes from the new chat only the workflow, start location, images, and tags that it copied there. It doesn't close a new chat that has other input, a typed draft included. Source: review finding.
- Decision: for a send that works locally, the last check before the message is submitted also covers a workspace switch that starts while the send waits. Source: review finding.
- Deferred: a first send that prepares a new worktree doesn't make that check. It works the same on `main`.
- Evidence: `testRefusedFirstSendKeepsInputTheNewChatGainedWhileItWaited`, `testRefusedFirstSendKeepsADraftTypedInTheNewChat`, and `testWorkspaceSwitchWhileAFirstSendWaitsRefusesTheSend` in `AgentComposerSubmissionAttemptTests`. No test sends a first message with a new worktree through the added check.
