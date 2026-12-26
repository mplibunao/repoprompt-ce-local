# Run ledger: Port upstream PR 884, part 1: keep saved Oracle rosters and group identity

Request: none · Plan: `multiple-oracles-2026-12-25.md`, pull request 1 of 8

Make the app read and keep the data that a later build will write for several Oracles, so that rolling back from that build to one with this change keeps the data. This part only reads and keeps it.

Base: `main` at `10d2b2c23`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Settings keep a saved roster, and only a malformed one blocks the file | done | engineer · Orchestrate 1/3: settings keep Oracle rosters | `feat(settings): keep a saved list of additional Oracle models` |
| 2. Chats keep their group fields | done | pair · Orchestrate 2/3: chats keep group fields | `feat(chat): keep the Oracle group a chat belongs to` |
| 3. The history limit counts conversations | done | pair · Orchestrate 3/3: history limit counts conversations | `fix(chat): count an Oracle group as one chat in the history limit` |
| 4. Fixes after the final reviews | done | | `fix(chat): count a group once when one of its chats can't be read`; `fix(settings): refuse to import a damaged version 6 file`; `docs(settings): name no last build in the rollback text`; `fix(chat): keep both groups when they list the same chat` |

Terms used below:

- An *Oracle* is the model that answers a question, a plan or a review.
- The *roster* is the saved list of additional Oracle models, which goes with the one primary Oracle model. Later parts allow four entries. This part keeps a longer list as it is.
- A *group* is one conversation held with the primary Oracle and its roster. A *lane* is one model's part of it, and each lane has its own chat file.

## 1. Settings keep a saved roster, and only a malformed one blocks the file

### What changed

- Decision: the settings file has two optional lists, `scalarPreferences.modelSelection.additionalOracleModels` and `additionalOracleModelRaws` on each workspace's Agent Models profile. A file with a nonempty list is stamped schema version 7, or 8 when it also has parameter pins. The names and numbers are the ones upstream uses. Source: approved plan.
- Decision: a load trims entries and drops blank ones. It keeps order, duplicates, unknown identifiers and entries past the fourth, so it never discards a saved model. Source: approved plan.
- Decision: a roster that isn't a list of strings still blocks the file, and the file's bytes don't change. The decoder reads such a value as no roster, because the compatible import decodes past the check and has to keep the other settings. Source: approved plan.
- Decision: the cleanup that removes OpenAI service-tier prefixes maps over both lists, as it does over the other saved models. An entry like `openai_tier__flex__`, with no model behind the prefix, becomes blank there and is dropped on the next load. Nothing writes one. Source: approved plan. A version that kept such an entry was removed in the refactor pass.

### Tests

- `testOracleRostersSurviveReloadAndUnrelatedSaves` replaces `testPopulatedUnportedOracleRosterFieldsArePreservedNotRewritten`, whose behavior this change reverses. `testMalformedOracleRosterBlocksWithBytesUnchanged` is new. Both are in `GlobalSettingsPersistenceSafetyTests`.
- Evidence, with one edit removed or broken at a time:
  - without the list in `setGlobalAgentModelsProfile` or in `normalizedAgentModelsProfile`, the first test failed on lost lists or on a version that stayed at 7 after clearing
  - without the version rule, it failed on version 2 for a global list and version 4 for a workspace list
  - with a check that accepts a string or a mixed list, the second test failed at the block check, for both places
  - with a decoder that throws, the second test failed at the import
- Evidence, after the change: `GlobalSettingsPersistenceSafetyTests` passes 12 of 12, `AutoRecommendationEngineScopedSettingsTests` 10 of 10 and `AgentModelsSettingsViewModelStaleEditTests` 9 of 9. `make dev-lint` and the app build pass.

### Reviews

- Known limit: if something else writes a roster to the file while the app runs, the app's next save replaces it with the settings it loaded earlier. Earlier builds refused to save over any roster. No build writes one yet, and item 4 says what has to land before one does.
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

- Decision: above the limit, the app first reads which group each file belongs to. It then keeps the newest 50 conversations, where a group counts once, and every conversation with a file it can't read. It deletes the other files. Source: approved plan, and item 4 for the order and the counting.
- The reading comes first because an unreadable lane doesn't say which group it belongs to, and the lane that does can come before or after it.
- Decision: a file above the limit that can't be read stays, where it was deleted before. The app can keep more files than the limit for that reason, and because a group counts once. Source: approved plan.
- Decision: a file that the debug profile isolation refuses counts as unreadable, as in the other code that reads chats. Source: review finding.
- A workspace with 50 chat files or fewer opens none of them for this check. With more, every listing reads them all.

### Tests

- Added `testHistoryLimitKeepsOrDropsWholeOracleGroups` to `ChatHistoryJSONOnlyTests`. It writes real files, lists them twice, and checks after each listing which files are on disk and which were returned.
- Evidence, with one step of the first version broken at a time:
  - with a limit that counts files, all three cases failed
  - with unreadable files counted but not kept, the two cases with an unreadable lane failed
- Evidence, after the change: `ChatHistoryJSONOnlyTests` passes 6 of 6 and `DebugProfilePersistenceIsolationTests` 21 of 21. `make dev-lint` and the app build pass.

### Reviews

- Not applied, from the code review: matching file names without regard to case. The app writes only uppercase IDs.
- Not applied, from the refactor pass: leaving a file's own name out of the names that belong to its group, because the group lists it anyway. This code deletes chats, so the rule is written out in full.

## 4. Fixes after the final reviews

- Defect: the limit counted while it read. With 48 ordinary chats, an unreadable lane, its readable sibling and one more ordinary chat, it counted the pair twice and deleted the last chat, which is the 50th conversation. A lane that lost its group fields to an older build had the same effect. Now the app reads every file's group before it counts.
- Decision: a file that can't be read is kept but takes none of the 50 places. The plan counted it as one conversation. Two unreadable lanes of one group would then take two places, and the 50th conversation would be deleted. Source: review finding.
- Defect: when a file couldn't be deleted, the app hid the error, deleted the rest of the group, and left all of its files out of the list. Now it logs the error, keeps the rest of that group, and lists every file that is still there. A lane deleted before the failure stays deleted.
- Defect: when a chat of one group wrongly lists a chat of another group, the app took that chat for a member of the group it read last. With 49 newer chats, it then deleted a chat of the 50th conversation. This needs damaged data, because the planned writer puts each chat in one group. Now the app logs the conflict and keeps both groups, also past the limit.
- Defect: the compatible import refused a settings file of version 6 with this app's lineage marker, but accepted it when the file also had content that blocks it, such as a damaged roster. Now it refuses both. A version 6 file without that marker can still be imported. #429 also asks for this for files from a newer version, which the app doesn't offer to import. That part is still open.
- `testMalformedOracleRosterBlocksWithBytesUnchanged` only loaded the damaged file. It now also tries to save, once from a store that was blocked when it loaded and once from a store that loaded the file before the damage. Only the second save reaches the check of the file on disk.
- `testHistoryLimitKeepsOrDropsWholeOracleGroups` has five more cases: the pair from the first defect in both orders, a group with no readable lane, two groups that list the same chat, and a group whose first file is locked. `testSameLineageV6IsRejectedOnLoadAndRefusedByCompatibleImport` has the damaged roster.
- Evidence, before the fixes: the pair with the unreadable lane first lost the 50th conversation in both listings. The locked group lost its second file and was missing from the list. Of the two groups that list the same chat, only the newest chat was left. The import accepted the version 6 file. Without the check before a save, the damaged file was overwritten.
- Evidence, with the rule for unreadable files taken out of the new code: the group past the limit whose second lane is unreadable was deleted. With unreadable files counted, the group with no readable lane pushed out the 50th conversation.
- Evidence, after the fixes: `ChatHistoryJSONOnlyTests` passes 6 of 6 and `GlobalSettingsPersistenceSafetyTests` 12 of 12. `make dev-lint` and the app build pass.
- Left out: a check that the settings file hasn't changed since the app loaded it. Upstream PR 973 has one. It belongs to every setting, so it's a port of its own (#545) and has to land before the part that writes a roster. Source: decision after the reviews.

## Saved data and rollback

- This change adds no preparation for going back to an earlier build while nothing writes a roster or a group. A later build that writes them can go back to a build with this change.
- With a roster in the settings file, every build before this change, which includes build 79, runs on default settings and saves no settings. `docs/architecture/settings-persistence.md` says how to go back that far.
- With a group in the chat files, every build before this change treats each lane as an ordinary chat. Saving a lane there drops its group fields. The history limit of those builds counts files, so it can delete some lanes of a group and keep the others. Copy each workspace's `Chats` folder before going back to one of them.
- Decision: a build with this change is promoted before any build that writes a roster or a group, so that the usual rollback target can read them. Source: approved plan.

## Deferred: live checks

I haven't run these yet. Their results go into the pull request description.

1. With a roster in both places of the settings file, the saved Oracle model loads and no settings warning shows.
2. After an unrelated setting is saved, both lists are unchanged and the file is stamped version 7, or 8 with parameter pins.
3. With one malformed list, the file's bytes don't change after a setting is saved, and the warning shows. The compatible import keeps the other list.
4. With valid lists, one `oracle_send` returns one answer.
5. A chat file with both group fields still has them, and its earlier message IDs, after another `oracle_send` in that chat.
6. With 48 ordinary chats, a lane without its group fields, its sibling and two more ordinary chats, only the last chat is deleted, in both orders of the pair.

## Findings outside the port

- Finding: nothing in the app writes the `chatHistoryLimit` preference, so its options for 200 chats and no limit can't be chosen. Not filed as an issue. Source: read in the code.
