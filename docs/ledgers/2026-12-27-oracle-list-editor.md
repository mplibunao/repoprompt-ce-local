# Edit the Oracle list in Settings

I used the list editor in upstream PR 884 as the starting point. Each workspace can use the global list or keep its own.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Edit the selected profile | done | `feat(settings): edit additional Oracles in the selected profile` |
| 2. Show the list in Agent Models | pending | |

## 1. Edit the selected profile

I used `updateSelectedProfile` for every edit so a change from another window takes precedence. A refresh while a menu is open can put a different row at the same index, even one with the same model. I made the row setter private so every selection goes through the menu's scope and profile checks. I log a refusal if either changed.

All four new tests failed when I disabled Add and let open menus write to the current row. After I made Add copy the primary and guarded the menu, all 13 tests in `AgentModelsSettingsViewModelStaleEditTests` passed, including the five-Oracle limit and workspace edits that leave the global profile and parameter pins alone.
