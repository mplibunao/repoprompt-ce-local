# Run ledger: Port upstream PR 884, part 1: keep saved Oracle rosters and group identity

Request: none · Plan: `multiple-oracles-2026-12-25.md`, pull request 1 of 8

Make the app read and keep the data that a later build will write for several Oracles, so that rolling back from that build to one with this change keeps the data. This part only reads and keeps it.

Base: `main` at `10d2b2c23`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Settings keep a saved roster, and only a malformed one blocks the file | done | engineer · Orchestrate 1/3: settings keep Oracle rosters | `feat(settings): keep a saved list of additional Oracle models` |
| 2. Chats keep their group fields | done | pair · Orchestrate 2/3: chats keep group fields | `feat(chat): keep the Oracle group a chat belongs to` |
| 3. The history limit counts conversations | done | pair · Orchestrate 3/3: history limit counts conversations | `fix(chat): count an Oracle group as one chat in the history limit` |

Terms used below:

- An *Oracle* is the model that answers a question, a plan or a review.
- The *roster* is the saved list of additional Oracle models, which goes with the one primary Oracle model. Later parts allow four entries. This part keeps a longer list as it is.
- A *group* is one conversation held with the primary Oracle and its roster. A *lane* is one model's part of it, and each lane has its own chat file.

## 1. Settings keep a saved roster, and only a malformed one blocks the file

### What changed

- Decision: the settings file has two optional lists, `scalarPreferences.modelSelection.additionalOracleModels` and `additionalOracleModelRaws` on each workspace's Agent Models profile. A file with a nonempty list is stamped schema version 7, or 8 when it also has parameter pins. The names and numbers are the ones upstream uses. Source: approved plan.
- Decision: a load trims entries and drops blank ones. It keeps order, duplicates, unknown identifiers and entries past the fourth, so it never discards a saved model. Source: approved plan.
- Decision: a roster that isn't a list of strings still blocks the file, and the file's bytes don't change. The decoder reads such a value as no roster, because the compatible import decodes past the check and has to keep the other settings. Source: approved plan.
- Decision: the cleanup that removes OpenAI service-tier prefixes maps over both lists, as it does over the other saved models. An entry that is only a prefix, with no model behind it, becomes blank there and is dropped on the next load. It names no model, and nothing writes one. Source: approved plan. A version that kept such an entry was removed in the refactor pass.

### Tests

- `testOracleRostersSurviveReloadAndUnrelatedSaves` replaces `testPopulatedUnportedOracleRosterFieldsArePreservedNotRewritten`, whose behavior this change reverses. `testMalformedOracleRosterBlocksWithBytesUnchanged` is new. Both are in `GlobalSettingsPersistenceSafetyTests`.
- Evidence, with one edit removed or broken at a time:
  - without the list in `setGlobalAgentModelsProfile` or in `normalizedAgentModelsProfile`, the first test failed on lost lists or on a version that stayed at 7 after clearing
  - without the version rule, it failed on version 2 for a global list and version 4 for a workspace list
  - with a check that accepts a string or a mixed list, the second test failed at the block check, for both places
  - with a decoder that throws, the second test failed at the import
- Evidence, after the change: `GlobalSettingsPersistenceSafetyTests` passes 12 of 12, `AutoRecommendationEngineScopedSettingsTests` 10 of 10 and `AgentModelsSettingsViewModelStaleEditTests` 9 of 9. `make dev-lint` and the app build pass.

### Reviews

- Not applied, from the code review: a second running copy of the app that loaded its settings earlier can save over a roster that another copy has written since. Build 78 refuses to save over any roster it finds on disk. This change lifts that refusal, so a roster follows the same rule as every other setting, where the last save wins. Nothing writes a roster yet.
- Not applied, from the code review: a file with a roster under a workspace key that isn't a UUID loads, but the app ignores that roster and the next save drops it. The app writes only UUID keys, and every other field under such a key is dropped the same way.
- Applied, from the refactor pass: the version rule reads the workspace profiles once, and the tests lost a repeated case and a repeated file read.
- Not applied, from the refactor pass: renaming `unportedContentPreservationDetail`. It still covers parameter pins for providers the distribution doesn't have.

## 2. Chats keep their group fields

### What changed

- Decision: a chat file has two optional fields. `oracleGroup` has the group's ID and the ordered list of its chats with their models. `oracleLaneOutcome` says how the lane's latest request ended: the request's ID, a status, a message and the ID of the answer's message. The full load, the list load and the save keep both. Source: approved plan.
- Decision: a status this build doesn't know reads as `failed`, so that a status added later can't make a chat unreadable after a rollback. The next save of that chat then writes `failed`. Source: approved plan.
- Copies made with a chat's Fork command or by forking a session have neither field. They are ordinary chats. Source: approved plan.

### Tests

- Added `testOracleGroupFieldsSurviveSaveListingAndReload` to `ChatHistoryJSONOnlyTests`.
- Evidence, with one edit removed at a time: without the fields in the list load, the test failed on the listed chat. Without them in the full load, it failed on the copy that `listStub()` makes for chat lists and on the renamed chat. With an unknown status that throws, the list load failed.
- Evidence, after the change: `ChatHistoryJSONOnlyTests` passes 5 of 5. `make dev-lint` and the app build pass.

### Reviews

- Not applied, from the code review: the test finds the status to replace by its exact JSON text. If the encoder's spacing changed, the test would fail, not pass by mistake.
- Not applied, from the refactor pass: removing the explicit list of coding keys in `ChatSession`. It was there before this change and doesn't affect it.
- A second review, which searched the whole app, found no path that drops the group fields of an existing chat.

### For later parts

- `OracleViewModel.autosaveSession` takes both fields from the file when a chat is unloaded, and ignores a value set in memory. The part that writes outcomes has to load the chat first or extend that merge.

## 3. The history limit counts conversations

The app keeps the newest 50 chats of a workspace and deletes the older files when it lists them. It counted files, so it could delete one lane of a group and keep the others.

### What changed

- Decision: above the limit, the app goes through the files from the newest until it has kept 50 conversations, and it keeps every file that a kept lane's group lists. It then reads each remaining file once and keeps the ones it can't read. Only after that does it go through the groups it could read, and it keeps a whole group when any of its chats is kept. It deletes what is left. Source: approved plan.
- The order matters because an unreadable lane doesn't say which group it belongs to, and a readable lane of the same group can come before it. Source: a design review of the plan.
- Decision: a file above the limit that can't be read stays, where it was deleted before. The app can keep more files than the limit for that reason, and because a group counts once. Source: approved plan.
- Decision: a file that the debug profile isolation refuses counts as unreadable, as in the other code that reads chats. Source: review finding.
- A workspace at or under the limit opens no file for this check. Above it, every listing reads all the files except the lanes that another lane's group already kept.

### Tests

- Added `testHistoryLimitKeepsOrDropsWholeOracleGroups` to `ChatHistoryJSONOnlyTests`. It writes real files, lists them twice, and checks after each listing which files are on disk and which were returned.
- Evidence, with one step broken at a time:
  - with a limit that counts files, all three cases failed
  - with unreadable files counted but not kept, the two cases with an unreadable lane failed
  - with the groups checked before the unreadable files are kept, only the case failed where the readable lane comes first
- Evidence, after the change: `ChatHistoryJSONOnlyTests` passes 6 of 6 and `DebugProfilePersistenceIsolationTests` 21 of 21. `make dev-lint` and the app build pass.

### Reviews

- Not applied, from the code review: matching file names without regard to case. The app writes only uppercase IDs.
- Not applied, from the refactor pass: leaving a file's own name out of the step that keeps its group, because the group lists it anyway. This code deletes chats, so the rule is written out in full.

## Saved data and rollback

- Going back to build 78 needs no preparation while nothing writes a roster or a group. A later build that writes them can go back to a build with this change.
- With a roster in the settings file, build 78 runs on default settings and saves no settings. `docs/architecture/settings-persistence.md` says how to go back that far.
- With a group in the chat files, build 78 treats each lane as an ordinary chat. Saving a lane there drops its group fields. That build's history limit counts files, so it can delete some lanes of a group and keep the others. Copy the workspace's `Chats` folder first if its groups matter.
- Decision: a build with this change is promoted before any build that writes a roster or a group, so that the usual rollback target can read them. Source: approved plan.

## Deferred: live checks

I haven't run these yet. Their results go into the pull request description.

1. With a roster in both places of the settings file, the saved Oracle model loads and no settings warning shows.
2. After an unrelated setting is saved, both lists are unchanged and the file is stamped version 7, or 8 with parameter pins.
3. With one malformed list, the file's bytes don't change after a setting is saved, and the warning shows. The compatible import keeps the other list.
4. With valid lists, one `oracle_send` returns one answer.
5. A chat file with both group fields still has them, and its earlier message IDs, after another `oracle_send` in that chat.

## Findings outside the port

- Finding: nothing in the app writes the `chatHistoryLimit` preference, so its options for 200 chats and no limit can't be chosen. Not filed as an issue. Source: read in the code.
