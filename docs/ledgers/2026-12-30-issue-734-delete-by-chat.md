# Delete chats by ID (#734)

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Keep earlier chats of the same tab and limit Clear to the original matches | Implemented | Chat deletion, part 1 | `fix(sidebar): delete chats by ID and keep Clear on the original matches` |

## Chat files and Clear

Several saved chats can share a tab ID. Once the tab closes, the index can point back to an earlier chat. The removal check in `AgentModeViewModel` now returns each tab's chat ID while the tab still exists. `PromptViewModel` passes those IDs to cleanup, including when the active workspace changes. Cleanup deletes each confirmed chat from disk and removes only its entry from the active workspace's index.

Clear records the matching archived rows and their related chats when the confirmation opens. The archive header includes matches beyond the current page. When the archive is collapsed, the sidebar looks up their chat IDs on Clear. A new unrelated row stays in the archive. A change to a targeted chat or its related tabs stops the command and refreshes the list.
