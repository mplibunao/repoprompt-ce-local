# Edit the Oracle list in Settings

I used the list editor in upstream PR 884 as the starting point. Each workspace can use the global list or keep its own.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Edit the selected profile | done | `feat(settings): edit additional Oracles in the selected profile` |
| 2. Show the list in Agent Models | done | `feat(settings): show the Oracle list in Agent Models`, `fix(settings): show offered model names for saved Oracle aliases` |

## 1. Edit the selected profile

I used `updateSelectedProfile` for every edit so a change from another window takes precedence. A refresh while a menu is open can put a different row at the same index, even one with the same model. I made the row setter private so each additional Oracle selection goes through the menu's scope and profile checks. I log a refusal if either changed.

All four new tests failed when I disabled Add and let open menus write to the current row. After I made Add copy the primary and guarded the menu, all 13 tests in `AgentModelsSettingsViewModelStaleEditTests` passed, including the five-Oracle limit and workspace edits that leave the global profile and parameter pins alone.

## 2. Show the list in Agent Models

I reused the primary picker for each row. Its usual fallback could show a different model when the saved one disappeared. I show the saved identifier in full so I can tell which row to change or remove. An empty primary now prompts me to choose a model before I can add another.

I combined the two label tests and added a saved alias. Both pickers showed `gemini-3-pro-preview` even when Gemini 3.1 Pro Preview was available. I now resolve aliases after an exact match fails and show the name only if the picker offers the resolved model. All 26 tests in `AIModelPreferenceRegressionTests` and `AgentModelsSettingsViewModelStaleEditTests` passed after the fix.

I checked for a repeat of the freeze fixed in #472. I used an offscreen 760 × 850 window in a debug test with the same five saved Oracles and all nine Codex models (130 picker choices and 151 role options). I discarded one warmup and timed nine fresh layouts per version. The previous page showed only the primary, so I also measured five copies of the picker without controls.

| Median time | Agent Models layout | Primary menu | First additional menu |
| --- | ---: | ---: | ---: |
| Previous page, one picker | 30.16 ms | 17.22 ms | n/a |
| Control, five plain pickers | 37.45 ms | 17.53 ms | 17.45 ms |
| Editor, five rows | 37.58 ms | 17.39 ms | 17.31 ms |

I timed the page from view model creation through layout. The pickers read the existing model list for their labels. Layout built zero menus, and each open built one menu with all 130 choices. I timed the menu callbacks through AppKit sizing without showing the menu. The probe ended before I changed the label for an unset primary. Each run logged `reloadRequired` for the temporary settings file after the test passed, outside the timed interval.
