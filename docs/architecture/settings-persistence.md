# Settings Persistence

Use this guide when changing durable settings, workspace overrides, Agent Models settings or MCP settings.

## Durable settings file

RepoPrompt CE stores app settings in the versioned JSON document at:

```text
~/Library/Application Support/RepoPrompt CE/Settings/globalSettings.json
```

The file is identified by two fields, not one:

- `schemaLineage` answers **who wrote this settings family**.
- `schemaVersion` answers **whether this build can read that family version**.

`schemaVersion` is meaningful only after the lineage is known. CE inherited numeric
settings versions from classic/internal RepoPrompt builds, and some dev/live installs
already have unlineaged `schemaVersion` 3/4 files in live Application Support folders.
Those numbers must not be treated as CE-native just because CE eventually reaches the
same numeric version.

## Classification matrix

| `schemaLineage` | `schemaVersion` | Behavior |
| --- | --- | --- |
| `repoprompt-ce.global-settings` | `<= currentSchemaVersion` | Load normally without rewriting merely because the schema is older. |
| `repoprompt-ce.global-settings` | `> currentSchemaVersion` | Preserve and block saves as a same-lineage future CE file. The UI does not offer compatible import for this lane. |
| `repoprompt-ce.global-settings` | in `rejectedExperimentalSchemaVersions` (v6) | Preserve and block saves. Explicit compatible import is refused; recovery is the only path. |
| any other non-empty value | any | Preserve and block saves as an incompatible/foreign schema. |
| absent | `<= legacyUnlineagedSchemaVersionCeiling` | Accept as legacy OSS CE. |
| absent | `> legacyUnlineagedSchemaVersionCeiling` | Preserve and block saves as incompatible/foreign, permanently. |
| header is undecodable but bytes are valid JSON | n/a | Preserve and block saves as incompatible/foreign. |
| bytes are not JSON | n/a | Back up as corrupt and write current defaults if the backup succeeds. |

## Minimum schema stamping

`GlobalSettingsDocument` is the single authority for the lowest schema capable of
representing its content. Schema-requiring features have fixed introduction constants:

- `baselineSchemaVersion = 2`
- `workspaceAgentModelsSchemaVersion = 4`
- `oracleRosterSchemaVersion = 7`
- `agentModelParameterPinsSchemaVersion = 8`

`requiredSchemaVersion` returns the maximum fixed feature version required by the
document. It must never use `currentSchemaVersion` as the version of an existing feature:
when another feature introduces v5, add a fixed constant for that feature and include it in
the maximum. Baseline CE content is stamped v2. A document is stamped v4 only when
`agentModelsSettingsByWorkspaceID` is nonempty. An Oracle roster is a saved list of
additional Oracle models, kept beside the Oracle model. A document is stamped v7 when the
global settings or any workspace Agent Models profile has a nonempty roster, whatever that
workspace's inheritance mode. It is stamped v8 when any global or
workspace Agent Models profile carries ACP parameter pins (see
[Parameter pins and unported-content preservation](#parameter-pins-and-unported-content-preservation)).
Save, compatible import, recovery, and default creation all use this content-derived
minimum. Lineage is still stamped on every CE write, and future-schema and unlineaged
preservation guards remain unchanged.

## Parameter pins and unported-content preservation

Schema v8 adds OpenCode-style ACP parameter pins to Agent Models profiles:

```text
globalDefaults.mcpAgentRoleModelParameters
globalDefaults.contextBuilderModelParametersByAgent
agentModelsSettingsByWorkspaceID.<id>.profile.mcpAgentRoleModelParameters
agentModelsSettingsByWorkspaceID.<id>.profile.contextBuilderModelParametersByAgent
```

Role buckets are keyed by `TaskLabelKind` raw values; Context Builder buckets by
`AgentProviderKind` raw values. A nonempty pin persists the displayed compound choice and
its bucket in one mutation, so a pin never references a model the surrounding selection no
longer names. Clearing is scoped to the displayed role selection or the Context Builder
read predicate. Bucket coherence is structural: a role bucket survives only while its role
override resolves to the same provider and canonical model (availability never
participates), and a Context Builder bucket survives only while the persisted Context
Builder model matches and the bucket's agent is the explicitly persisted Context Builder
agent. Coherence never rewrites unsupported saved values; they remain stored intent that
the UI can display and a real run rejects.

The v8 fence is the pin constant above; documents without pins keep their lower
content-derived stamp. This distribution never wrote numeric v5. Upstream does, under the
same lineage marker, for Context Builder behavior. v5 has no rejection fence: a same-lineage
v5 file loads as an ordinary older document. Numeric v6
(`rejectedExperimentalSchemaVersions = 6...6`) was written only by experimental builds and
is rejected on load and refused by compatible import.

After checking the header, `GlobalSettingsFileStore` scans the contents before
decoding the settings. A save compares the file with the bytes the store last
loaded or wrote. If an editor adds a malformed roster, the running app reports
a changed file on its next save. On reopening, the app reports incompatible
content. The scan looks for two problems.

- an Oracle roster that isn't a list of strings (global
  `scalarPreferences.modelSelection.additionalOracleModels` and workspace
  `profile.additionalOracleModelRaws`); a missing value, null and any list of strings,
  including an empty one, pass;
- parameter structures containing provider or kind enum raw values this build cannot
  represent, in either pin field at either the global or workspace level.

Effort `valueRaw` strings are deliberately not scanned: an unadvertised saved value is
valid stored intent, not unrepresentable content. Legacy plain-string maps such as models
by agent and role overrides predate parameters and keep their existing tolerance. Blocked
content uses the incompatible-schema preservation path and banner. Compatible import
remains a user action with a byte-for-byte backup: it decodes CE-known fields but still
refuses same-lineage v6. It keeps valid rosters and the pin fields that this build can
represent, and leaves a malformed roster only in the backup. No general-purpose
unknown-field storage backs these rules.

Local build 78 was the last build without roster support. You can go back to
build 79 without removing a roster. Earlier builds leave a file with a nonempty
roster unchanged and run on in-memory defaults. Every setting in the file looks
reset and changes won't persist. Restoring the older build
from its [release archive](../releasing.md#rollback-unit) avoids this, because the restore
also puts back the settings file from the archive.

To go back and keep the current files, quit the app and copy each workspace's `Chats` folder
first. An older build drops the group fields of an Oracle chat when it saves the chat, and it
can delete some chats of a group and keep others. For local builds 42 through 78, delete
`additionalOracleModels` and every `additionalOracleModelRaws` from the settings file before
you launch that build. Its compatible import also works. It keeps the other settings and
leaves the rosters only in the backup. A build before 42 also refuses the file's schema
version, so restore that one from its release archive.

## False-v4 normalization

One development path stamped baseline-only CE documents with schema v4. On load,
`GlobalSettingsFileStore` repairs such a document only when the lineage is exactly CE,
the version is exactly v4, complete typed decoding succeeds, `requiredSchemaVersion` is
v2, and the raw `agentModelsSettingsByWorkspaceID` key is absent or an empty object.

Before changing the live file, the store copies its original bytes exactly to a
timestamped `Backups/globalSettings.false-v4-*.json`. It then updates only the raw root
`schemaVersion` value to v2 and atomically replaces the live file. Raw JSON is used so
unknown keys and values survive. A successful repair is idempotent.

The repair never applies to nonempty workspace profiles, future versions, foreign or
unlineaged v4 files, wrong-type Agent Models fields, partial/corrupt documents, or typed
decode failures. A present `agentModelsSettingsByWorkspaceID` value of `null` or any
other non-object shape is not equivalent to an absent key: the original bytes are
preserved and persistence is latched closed. If verification, backup, or atomic
replacement fails, the same fail-closed rule applies. Startup default seeding and
ordinary mutations cannot bypass that latch; explicit backup/reset remains available.

The rollback boundary uses a test-only codec frozen from annotated tag `v1.0.28`
(`65d473858d7a140dc82364f4b359482d6dc5ce80`), peeled commit
`1b185f74e72af3000550796b3d1d7476d244e546`. That source defines the seven-field v2
root contract. Tests exercise baseline and normalized files across patched → v1.0.28 →
patched round trips. Genuine same-lineage v4 workspace-profile documents are outside
that rollback compatibility guarantee.

## Frozen legacy ceiling

`GlobalSettingsDocument.legacyUnlineagedSchemaVersionCeiling` is intentionally frozen at
`2`: the last schema version OSS CE wrote without `schemaLineage`. Do not raise it when
`currentSchemaVersion` increases.

Classic/internal RepoPrompt wrote unlineaged v3/v4 `globalSettings.json` files before CE
introduced `schemaLineage`. CE therefore skipped numeric schema v3 rather than claiming a
version that existing classic/internal installs had already written without lineage. An
unlineaged version above the frozen ceiling is foreign forever, even after CE reaches v3/v4
numerically. This prevents old live/dev files from being silently adopted and overwritten by
a newer CE build.

The settings persistence guardrail retains this frozen-ceiling behavior; the former timing-sensitive XCTest references were removed during the test cleanup.

## Concurrent writes

At startup, `GlobalSettingsFileStore` tries to lock `globalSettings.json.lock`
beside the settings file. If another writer holds the lock, the store retries
for about two seconds. If the lock is still busy, the store reads the file
without the lock. Atomic replacement means it sees a complete document.
Either way, it remembers the exact bytes it read for the next save.

The store still needs the lock to create a missing file or back up a corrupt
one. It also needs the lock to repair a false v4 stamp or write a startup
migration. If one of those writes has to wait, the app uses any settings
it could decode and blocks saves until recovery.

A font refresh uses only the text size and leaves the recorded bytes alone.
The app ignores font refreshes while saves are blocked.

Writers try to take the same lock without waiting. Before preparing a change,
the store compares the file with the bytes it last loaded or wrote.
Startup migration applies its changes to those checked bytes, preserving
unrelated fields. Normalization, corrupt-file recovery, import and reset copy
the original bytes to `Backups` before replacement. The store checks the
file again immediately before replacing it atomically. A successful write
records the bytes it wrote. The app never saves without the lock.

The lock file stays in place when the JSON file is replaced. Older builds without
this check, scripts and editors can ignore it. They can still race a save
after its last comparison. Even a whitespace edit counts as a change.

## Recovery lanes

If one of these four reasons blocks a save, your changes stay in memory.
Settings doesn't offer import or reset for these cases. Note any unsaved
edits before quitting and reapply them after reopening.

| Reason in `app_settings` | What to do |
| --- | --- |
| `settings_changed_on_disk` | Quit and reopen RepoPrompt to load the other writer's file. |
| `settings_missing_on_disk` | Restore the missing file, then quit and reopen. A new launch treats an absent file as a new profile. |
| `settings_load_failed` | Check access to the settings directory, then quit and reopen. This includes a busy lock when the app needs to create a missing file or back up a corrupt one. A failed migration or replacement after a corrupt file backup also gives this warning. |
| `settings_writer_busy` | After the other writer finishes, choose **Try again** in Settings. The app checks the file again. |

Returning the old bytes after a conflict or failed read doesn't enable saves.
The app must load the file again at launch. If the file changes while another
warning is active, the conflict takes precedence on the next write attempt.

For other failures, the available actions depend on the file the app read.

- **Same-lineage future CE**: show the file or reset after backing it up. Compatible import
  is intentionally unavailable because an older build cannot know how to preserve future CE
  fields.
- **Same-lineage rejected experimental (v6)**: recovery only. Compatible import is refused
  to mirror the load-time rejection.
- **Incompatible/foreign JSON**: offer compatible import. Import backs up the original
  byte-for-byte, decodes CE-known fields, writes a current-schema CE file, and leaves
  unknown fields only in the backup. Files blocked by the content scan use this lane too, and
  [Parameter pins and unported-content preservation](#parameter-pins-and-unported-content-preservation)
  says what the import keeps.
- **Save failure**. Retry after fixing permissions or freeing disk space.
  Reset requires a previously loaded file that still matches. A failed
  first creation can retry only while the path remains empty.

Import and reset reload settings only after a successful replacement. A
failure before replacement leaves the primary file alone. A completed backup
can remain in the Backups folder.

Telemetry enablement has a `UserDefaults` mirror so startup can make a safe decision before
the canonical JSON document is available. A successful settings load synchronizes that
mirror from JSON. When a same-lineage future or incompatible/foreign schema blocks the
load, an existing mirror is preserved; if no mirror exists, telemetry defaults off. Other
load failures, including corrupt input, force the mirror off. Missing settings remove a
stale mirror so the build default applies, and successful user-initiated recovery
resynchronizes the mirror from the replacement current-schema document. None of these
mirror decisions bypass the blocked file's byte-preservation and save latch.

Blocked-persistence warnings may be dismissed in workspace windows for the current app
session. The store owns dismissal across workspace windows and clears it when the reason
changes or persistence unblocks. It is never stored in `UserDefaults`. The Settings
window always shows the active warning and recovery controls.

## Agent Mode Handoff instructions

The reusable titlebar Handoff default is one optional app-wide scalar:

```text
scalarPreferences.agentMode.agentSessionHandoffInstructions
```

This setting is global across workspaces. It does not use the Agent Models
workspace-profile system, which is feature-specific rather than a generic
layered-settings authority. Workspace-scoped Handoff instructions require a
separate persistence and migration design.

The field is a JSON string when present. An absent or decoded `null` field resolves to
exactly `""` through `GlobalSettingsStore.agentSessionHandoffInstructions()` without
materializing the field or rewriting the file. The typed setter preserves text verbatim:
leading and trailing whitespace, blank lines, and whitespace-only values are significant.
Setting exactly `""` removes the optional field (`nil`); clearing an already absent field
is an accepted no-op that does not publish or save.

Supported UI and store writes accept at most 20,000 Swift `Character`s, counted with
`String.count`. Exactly 20,000 is valid. The setter rejects 20,001 or more without changing
memory or disk and never trims or truncates. An oversized value from externally authored
JSON remains loaded so Settings can show the full invalid draft for correction or clearing;
it does not make the document corrupt or authorize a compatibility fallback that silently
omits configured instructions.

This scalar belongs to the existing baseline scalar container, requires no schema-version
bump or migration, and leaves baseline-only documents stamped v2. Compatible import retains
a type-compatible string. False-v4 normalization changes only the raw root `schemaVersion`,
so the raw Handoff field and its exact value survive unchanged. Setting or clearing this
field uses the sibling-preserving Agent Mode scalar update path.

The setting is intentionally local to the Agent Mode settings UI and titlebar Handoff flow.
It has no `app_settings` descriptor, catalog key, getter, setter, candidate schema, or MCP
tool property. Do not expose `agent_mode.handoff_instructions` (or an equivalent key)
without a separate public-surface design and migration decision.

If global-settings persistence is blocked, an accepted Save or Clear remains active in
memory for the current launch and the Handoff card surfaces a noninteractive warning. The
existing global-settings warning and recovery controls remain the only recovery authority;
the card does not roll back the accepted value or create a second recovery path.

## Context Builder behavior

The seven controls shown in Settings → Context Builder use one app-wide scalar group:

```text
scalarPreferences.contextBuilder.contextTokenBudget
scalarPreferences.contextBuilder.analysisTokenBudget
scalarPreferences.contextBuilder.enhancementMode
scalarPreferences.contextBuilder.questionTimeoutSeconds
scalarPreferences.contextBuilder.allowUIClarifyingQuestions
scalarPreferences.contextBuilder.allowMCPClarifyingQuestions
scalarPreferences.contextBuilder.followUpAnalysisEnabled
```

`GlobalSettingsStore.contextBuilderBehaviorSettings()` resolves a complete non-optional `ContextBuilderBehaviorSettings` value through `ContextBuilderDefaults`; the whole-snapshot setter preserves sibling scalar groups and publishes through the store. Every window reads this same authority. Workspace and tab changes do not change these values, and Context Builder behavior does not use Agent Models workspace inheritance.

The optional scalar group is baseline schema-v2 content. It does not add a feature-version constant or change `requiredSchemaVersion`: documents without workspace Agent Models profiles remain v2, documents with profiles remain v4, and all future/foreign preservation and false-v4 rules continue to apply.

When the scalar group is absent, load and reload migrate legacy workspace fields deterministically. Workspace entries are sorted by UUID string, then each field independently takes the first applicable value; invalid enhancement modes are skipped and missing values use `ContextBuilderDefaults`. The complete scalar group is materialized and legacy `ChatGlobalSettings` Context Builder fields are stripped. Startup normalization writes these changes, an absent `scalarPreferences.fileSystem.globalIgnoreDefaults` value, and repairs to invalid Oracle ↔ Built-in Chat synchronized-model state through one raw-preserving transaction. The transaction patches only its owned JSON paths, canonicalizes workspace Agent Models UUID keys with the same deterministic winner used during typed decoding, and preserves unknown root, scalar, global-default, workspace, and UUID-backed profile fields, including when false-v4 normalization runs first. Compatible import reconstructs UUID-keyed maps from decoded projections before content-derived schema stamping while retaining the original bytes in the import backup. If persistence is blocked or the save fails, repaired values remain active in memory while the original disk bytes remain under the existing recovery contract. Those optional workspace properties remain decode-compatible legacy migration inputs only. Dormant `GlobalDefaults.discoveryTokenBudget` and `discoveryEnhancementMode` never participate in migration or runtime resolution.

The legacy nested tab key `discover.autoGeneratePlan` is ignored on decode and disappears when that tab is re-encoded. Context Builder instructions, selected prompt IDs, and follow-up type remain tab-specific. Global behavior is never mirrored back into workspace or tab documents.

UI and MCP runs resolve an immutable `ContextBuilderRunBehavior` alongside the run’s prompt and selection snapshot before asynchronous provider work. UI runs use Context Budget when Follow-up Analysis is disabled and Analysis Budget plus the captured tab-selected follow-up (plan, review, or question) when enabled. MCP runs with `response_type` omitted or set to `clarify` use Context Budget; `plan`, `question`, and `review` use Analysis Budget independently of Follow-up Analysis. MCP inactive-target safety disables clarifying questions while retaining the global budgets, enhancement mode, and timeout. Later Settings edits or disk reloads affect future runs only.

Context Builder `ask_user` calls without an explicit timeout use the Question Timeout captured for that run. Question Timeout is also the live app-wide default for Agent Mode `ask_user`; Agent Mode reads the current global value rather than a Context Builder run snapshot. The seven behavioral controls are managed in the UI and are not exposed through the MCP `app_settings` catalog.

## Agent Models profiles

Agent Models settings cover the controls shown on Settings → Agent Models:

- Oracle model (`planningModelRaw`)
- Additional Oracles (`additionalOracleModelRaws`) and their switch (`additionalOraclesEnabled`)
- Built-in Chat model (`preferredComposeModelRaw`)
- Oracle ↔ Built-in Chat sync toggle
- Context Builder agent/model
- MCP sub-agent role defaults
- MCP role-label discovery filtering
- ACP parameter pins (OpenCode effort) for role defaults and Context Builder agents

These fields are grouped in `AgentModelsSettingsProfile`. **Add Oracle** copies the
primary model into a new row in the selected profile, up to four additional Oracles.
A saved list keeps its order and duplicates, even if it already exceeds that limit.
Changing the primary or syncing it with Built-in Chat leaves the list alone.
Missing models show their saved identifiers. Only additional Oracles can be removed.

`additionalOraclesEnabled` is on when the field is missing. While it's off, a new Oracle
conversation asks only the primary model, and a request that names additional Oracles fails.
The list stays, and a conversation that already has several Oracles keeps asking all of
them. The field doesn't change the schema version: a build without it ignores the field and
drops it the next time it saves, so a nonempty list answers again.

### Global profile

The global Agent Models profile is not a separate JSON blob. It is projected from existing durable fields:

| Profile field | Backing setting |
| --- | --- |
| `planningModelRaw` | `scalarPreferences.modelSelection.planningModel` |
| `additionalOracleModelRaws` | `scalarPreferences.modelSelection.additionalOracleModels` |
| `additionalOraclesEnabled` | `scalarPreferences.modelSelection.additionalOraclesEnabled` |
| `preferredComposeModelRaw` | `scalarPreferences.modelSelection.preferredComposeModel` |
| `syncChatModelWithOracle` | `scalarPreferences.modelSelection.syncChatModelWithOracle` |
| `contextBuilderAgentRaw` | `globalDefaults.discoverAgentRaw` |
| `contextBuilderModelsByAgent` | `globalDefaults.discoverModelsByAgent` |
| `mcpAgentRoleOverrides` | `globalDefaults.mcpAgentRoleOverrides` |
| `mcpAgentRoleModelParameters` | `globalDefaults.mcpAgentRoleModelParameters` |
| `contextBuilderModelParametersByAgent` | `globalDefaults.contextBuilderModelParametersByAgent` |
| `restrictMCPAgentDiscoveryToRoleLabels` | `scalarPreferences.agentMode.restrictMCPAgentDiscoveryToRoleLabels` |

Use `GlobalSettingsStore.globalAgentModelsProfile()` and `setGlobalAgentModelsProfile(_:contextBuilderWriteIntent:)` for whole-profile reads/writes. The write intent distinguishes user-owned Context Builder changes from automatic seeding while allowing unrelated model changes to preserve the existing ownership marker. User-driven Context Builder edits and workspace-to-global copies mark the selection as user-defined; automatic seeding stores an explicit unmarked state and never demotes an established user choice.

Global Agent Models profile writes publish the updated state and post `.agentModelsSettingsDidChange(scope: .global)` after attempting persistence. Direct global setters for planning, Built-in Chat, sync, and role-label discovery filtering post the same notification when their profile values change.

### Workspace profiles

Workspace-specific Agent Models settings are stored in:

```swift
GlobalSettingsDocument.agentModelsSettingsByWorkspaceID
```

Each entry is a `WorkspaceAgentModelsSettings` value:

- `inheritanceMode: .useGlobalSettings | .useWorkspaceOverrides`
- `profile: AgentModelsSettingsProfile?`

A workspace in `.useGlobalSettings` resolves to the global profile even if it has an inactive saved profile. Switching to `.useWorkspaceOverrides` materializes a complete workspace profile from the current global profile when none exists. This keeps override editing deterministic and avoids partial per-field fallback rules.

`WindowSettingsManager` forwards scoped Agent Models reads/writes to `GlobalSettingsStore`; it does not create a window-local overlay for these settings.

Durable Agent Models profile values use trim-only normalization: surrounding whitespace and empty strings are normalized, but unknown nonempty provider identifiers, model identifiers, and map keys are preserved for forward and rollback compatibility. Catalog validation and executable fallback belong at runtime; loading or saving the settings document must not replace unknown durable values with current defaults.

## Effective runtime resolution

Runtime consumers should read the effective profile instead of directly reading scattered global fields or legacy workspace Context Builder fields:

```swift
GlobalSettingsStore.effectiveAgentModelsProfile(workspaceID:)
```

Resolution order:

1. No workspace ID → global profile.
2. Missing workspace settings → global profile.
3. Workspace set to `.useGlobalSettings` → global profile.
4. Workspace set to `.useWorkspaceOverrides` with a profile → workspace profile.

The following runtime surfaces use this effective profile:

- `PromptViewModel` for Oracle/Built-in Chat model settings.
- `ContextBuilderAgentViewModel` for Context Builder agent/model selection.
- `MCPAgentRoleDefaultsService` and MCP agent tools for role-label defaults in the active workspace.
- `AutoRecommendationEngine` for recommendation satisfaction and apply targets.

Context Builder agent/model selection follows the effective Agent Models profile. A saved agent and model stay selected while they can't run: a run first checks the agent once more, and if that fails, the run fails with the reason and no other agent takes over. `AutoRecommendationEngine` picks an agent only when none is saved, or when this build doesn't recognize the saved ID. The seven Context Builder behavioral controls use the app-wide scalar authority described in [Context Builder behavior](#context-builder-behavior).

## Change notifications

Scoped Agent Models writes post:

```swift
Notification.Name.agentModelsSettingsDidChange
```

Payload keys are defined by `AgentModelsSettingsNotification`:

- `scope`: `global` or `workspace`
- `workspaceID`: included for workspace changes

Global changes refresh all Agent Models projections. Workspace changes should refresh only consumers bound to that workspace. Consumers should then re-read through `effectiveAgentModelsProfile(workspaceID:)`.

## MCP `app_settings` scope

For settings stored in JSON, `set` can apply a change in memory while saving
is blocked. The formatted reply includes one warning with the reason code.
Raw JSON includes `persistence_blocked`, `persistence_block_reason` and
`persistence_warning`, including on a repeat request for the same value.
Both `changed` and `applied` tell you whether the requested value differed
from the old value. Requesting model sync without a planning
model can return two true flags even though the setter leaves sync off.
Compare `new_value` with the request to see what took effect. Check the
persistence fields separately to see whether saving was blocked. Debug
settings stored only in `UserDefaults` don't inherit a warning about the JSON file.

The MCP `app_settings` surface remains global for model-related keys such as:

- `models.planning_model`
- `models.additional_oracle_models`
- `models.additional_oracles_enabled`
- `models.preferred_compose_model`
- `context_builder.agent`
- `context_builder.model`

Those keys write the global backing fields. Workspace-specific Agent Models overrides are not exposed through `app_settings`; they are selected by the active RepoPrompt workspace/window and resolved by runtime services.

`context_builder.agent` and `context_builder.model` read and write the stored global Context Builder selection, independent of provider availability, so reads return a saved agent ID unchanged even when this build doesn't recognize it. Clearing `context_builder.model` removes only a known saved agent's own model slot, and at runtime that agent runs its catalog default without saving it. With an unknown saved agent, clearing is a no-op. Availability checks belong to [runtime resolution](#effective-runtime-resolution).

## Non-goals and migration notes

- Do not resurrect the old Context Builder drift resolver. Agent Models and runtime code should use the effective Agent Models profile, not compare against legacy `ChatGlobalSettings.contextBuilder*` fields.
- Do not add a second global Agent Models blob unless there is a separate migration plan; the global profile intentionally maps to existing fields.
- Existing workspaces default to `Use global settings`. Workspace overrides are opt-in and materialized from the current global profile.
- Orphaned workspace-keyed settings are intentionally retained. Pruning remains deferred until authoritative workspace IDs can drive one atomic sweep across every workspace-keyed settings map.
