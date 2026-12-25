# Run ledger: loaded chats and their approval setting

Request: none · Plan: none, each item was specified directly

Each chat has an Auto Edit setting. The chat's session and `ApplyEditsApprovalStore` both hold it. This run keeps the two in agreement.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. A loaded chat's setting | done | pair · Orchestrate 1/1: edits use the loaded chat's setting | `fix(agent-mode): use a loaded chat's approval setting for its edits` |

## 1. A loaded chat's setting

- Decision: a load writes the session's setting to the store and waits for that write before it returns. The revision check before the file is applied is unchanged. Source: user.
- Decision: opening a chat through a link checks that the tab still has the same session once the load returns. Source: review finding.
- Evidence: `testLoadedChatAutoEditSettingReachesTheApprovalStoreAndAUserChangeReplacesIt` and `testLoadUnderMCPControlKeepsAutoEditOnAndControlRestoresTheSavedSetting` in `AgentTranscriptRestorationBindingTests`.
