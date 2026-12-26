# Prevent stale global settings saves

I split upstream PR 973 for #545. I can protect settings from a stale save
without replacing live settings in open windows.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Refuse stale writes and explain recovery | Done | `fix(settings): refuse stale global settings writes` |
| 2. Reload in place | Follow-up pull request under #545 | |
| 3. Report blocked saves through `app_settings` | Done | `fix(mcp): report unsaved app settings in formatted replies` |
| 4. Protect the roster on a second startup | Done | `fix(settings): block writes of defaults after repeated startup` |

## Decisions from the design review

1. I split refusal and reload into separate pull requests. Reload needs coordinated changes to caches and the running interface. I left that work in #545.
2. I kept unsaved values in memory. If the file changed, disappeared or failed to load, I ask the user to quit and reopen. Only an ordinary busy or failed save offers **Try again**.
3. I decide whether a save may proceed from the last observation and the reason for the block. Restoring the original bytes after a failed read can't authorize a stale save.
4. I kept explicit reset and compatible import for the files they can recover. Both compare before backup and replacement and reload only after replacement succeeds.
5. I use one locked startup read. Its result tells the store whether to sync, clear or preserve the telemetry preference, or turn it off.
6. I copy the checked bytes for all four backup kinds. I compare the primary again before replacing it. I don't reread the backup.
7. I replaced three preservation flags with one record of the file. A change takes precedence over a previous block. A font refresh can't adopt the file or overwrite a blocked edit. I refuse imports from newer CE schemas even if the file also contains a malformed roster.
8. I kept the existing five warning texts. The formatted `app_settings` reply shows one warning with its code, only for settings stored in the JSON file.
9. I refuse writes if the volume can't lock the file. Installing settings must never call a getter that saves them.
10. I started with two stores on one file. I also check contention during migration, an edit between comparisons and a second writer after failed creation.
11. I will check recovery by relaunching the debug app. For each live change I first read the current Boolean and then send its opposite.
12. I documented the limits of advisory locking and the rollback boundary. Build 78 was the last build without rosters. Build 79 reads them.

## 1. Refuse stale writes

On the original build, `testStaleStorePreservesNewerRostersUntilRelaunch` failed
five assertions. A tooltip change cut a 1,743-byte file to 1,165 bytes. I lost
both the global roster and the roster saved on an inheriting workspace.

I kept the design review's requirement that import act on a file the store has
already classified. A direct import from a fresh store returns false. I also
fixed a race found in review. If a file appears while I create the first
settings file, I leave it alone and keep telemetry off. Clearing the mirror
could lose an explicit opt-out.

I ran formatting, lint and 55 focused tests across settings persistence, debug
profile isolation and the app settings service. All passed. The two-store test
now preserves both lists and the exact bytes. The other cases cover retry after
contention, a failed read followed by restored bytes, migration, recovery and
the telemetry mirror. The live checks still require a debug build.

## 3. Report blocked saves through `app_settings`

I used the registry's existing list of debug settings to exclude writes that
only touch `UserDefaults`. I kept the recovery message and code in one warning
in the formatted reply. I left the existing meanings of `changed` and `applied`
alone.

Before the change, eight assertions failed across the two service tests.
The normal reply hid the warning and a debug preference inherited it.
`testStaleSettingWarnsInBothRepliesWithoutAffectingUserDefaults` now checks
both formats, a repeat request, the saved debug preference and the bytes
of the newer file. I ran formatting, lint and all 56 focused tests successfully.
I also checked the rollback wording against the tags for local builds 78
and 79.

## 4. Protect the roster on a second startup

I followed the code review finding about reusing a file store after a busy
save. A second startup can return defaults while the store remembers the
original file. I block writes of those defaults until a full load. Retrying
the original edit without another startup still works.

Before the fix I saved the returned defaults. The file shrank from 1,339
to 259 bytes and lost the roster. I ran the new migration case against
build 79's file store. It overwrote another store's completed change to
the ignore rules. The port already refused that write. The new test checks
the refusal and the exact bytes left on disk.

I corrected the warning for a blocked reply without a message. I verified
that the old fallback said the change failed even when it took effect.
Formatting, lint, all 58 focused tests and the MCP build passed.
