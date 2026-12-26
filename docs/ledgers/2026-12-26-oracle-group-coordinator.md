# Run ledger for Oracle groups

A group sends one request to two to five Oracles. Each answers in its own chat, called a lane. The first lane is the primary.

I ported the coordinator and result from upstream PR 884, the handling of a failed primary from upstream PR 1011 and the guidance for comparing answers from upstream PR 1341. The app and its MCP tools don't call this code yet.

| Item | Outcome | Session | Commits |
| --- | --- | --- | --- |
| 1. Collect the answers | done | Oracle group results and coordination | `Collect Oracle answers in roster order` and `Skip cancelled Oracle lanes and format the lane list without answers` |

## 1. Collect the answers

I check the whole group before starting any lane. Since a model can appear twice, the chat ID tells the lanes apart. When the primary fails, the reply keeps the primary's chat ID and the other answers. It omits the top-level `response`. A failed lane keeps its unfinished answer verbatim in `error.partial_response`.

I missed upstream's cancellation check in the first version. A run cancelled before it began could still call every Oracle. I now check for cancellation just before each call. If the run was already cancelled, the results still include every lane, each marked `cancelled`.

I followed upstream's rule for errors. I use `Oracle lane failed.` for a blank message and keep the first 512 characters of an error without a code. I keep the full message from `OracleLaneFailure` unless it's blank.

## Differences from upstream

I followed the agreed scope for the app. I kept the rules for chat IDs, error types and how to encode the reply in the runtime so callers can share them.

- I kept the coordinator independent of storage and providers. It uses a UUID for the group and plain lane values. I left out the group document, turns, ownership, member index, frozen context, claims, progress events and background requests.
- I trim chat IDs for comparison the way [the chat tools](../../Sources/RepoPrompt/Features/Chat/ViewModels/Oracle/OracleViewModel+MCP.swift) do and return them as supplied. I leave model and provider IDs to the caller. `OracleLaneFailure` is an alias for `OracleLaneError`.
- A thrown failure keeps its original fields. When the caller cancels a run, a lane that returns an answer keeps it. A lane that throws or returns nothing counts as `cancelled`.
- I derive the role and status from each lane. `OracleGroupMCPCodec` encodes the reply and adds the primary chat ID and answer. It omits `execution_profile`, elapsed time and reply IDs. I use five error codes, including `provider_failed` where upstream uses `provider_error`. I use the provider's localized description where upstream uses `String(describing:)`.
- I accept warnings with any status and omit the `lane_failures` warning. The answer count and lane list show which Oracles finished.
- I number the primary `Oracle 1`, list each model and chat ID, and print warning messages after the list. I kept the guidance for comparing answers fixed and left out the follow-up reminder and Settings override.
- A short reply points to a file with the answers. I let it omit the instruction to read through the end marker, the last line of a full reply. Each row has an `isPartial` flag so the short reply can still mark unfinished answers.

## Checks

I ran `make dev-test FILTER=RepoPromptDomainRuntimeTests.OracleGroupCoordinatorTests`. On the first version, the new cancellation test recorded both calls, and the error test got blank and oversized messages. After the fixes, the suite passed with ten tests. I compared the text before the answers in the three-lane test. It matched the original 1,459 bytes exactly. The short reply omits only the line that starts with `Read every lane`.

I also saw the tests fail when I ran the lanes one at a time and when I treated a provider read cut short by cancellation as an empty answer. `make dev-swift-build` passed with `PRODUCT=RepoPrompt` and `PRODUCT=repoprompt-mcp`.
