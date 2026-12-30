# Run ledger for the refused workspace switch test

Issue #739. A switch waits for an agent start in another window. The test checks that the runtime then gets the latest edit, including when the writer took it back during the wait.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Match the prompt tool in the test helper | done | Codex, workspace tests | `test(workspace): show the stored prompt in the matching editor` |

## 1. Match the prompt tool in the test helper

- Issue #739 suggested calling `showReplacedPrompt` in `PromptEditSaveTests.store` after updating the stored tab. This follows `commitPromptContextToUI` in `MCPServerViewModel+TabContext.swift`. The workspace manager checks the workspace and tab before changing the editor.
- On December 30, 2026, the focused test and all 57 tests in `PromptEditSaveTests` passed. Formatting, lint and the app build passed.
- In one test build based on `e32f0cf7b`, skipping only the new call gave 3 failures in 300 repeats. All 300 passed with the call. In a separate check, publishing a snapshot just after the helper stored `typed` put `First` back in the tab without the call. With it, the snapshot kept `typed`.
