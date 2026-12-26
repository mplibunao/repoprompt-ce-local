# Run ledger for Oracle groups

A group sends one request to two to five Oracles. Each answers in its own chat, called a lane. The first lane is the primary.

I ported the coordinator and result from upstream PR 884, the handling of a failed primary from upstream PR 1011 and the guidance for comparing answers from upstream PR 1341. The app and its MCP tools don't call this code yet.

| Item | Outcome | Session | Commits |
| --- | --- | --- | --- |
| 1. Collect the answers | done | Oracle group results and coordination | `Collect Oracle answers in roster order` |

## 1. Collect the answers

- I check the whole group before starting any lane. Since a model can appear twice, I compare chat IDs after trimming them the way [the chat tools](../../Sources/RepoPrompt/Features/Chat/ViewModels/Oracle/OracleViewModel+MCP.swift) do.
- I kept the primary's chat ID and its finished answer as the top-level fields. If the primary fails, the group keeps that chat ID and the other answers. It omits the top-level `response`. I let warnings accompany any status so a warning about saving an answer can't turn a success into a failure.
- I use one error type so a failed lane keeps its unfinished answer verbatim in `error.partial_response`. When the caller cancels a run, a lane that returns an answer keeps it. A lane that throws or returns nothing counts as cancelled.
- `make dev-test FILTER=RepoPromptDomainRuntimeTests.OracleGroupCoordinatorTests` passed with eight tests. I saw the tests fail when I ran the lanes one at a time and when I treated a provider read cut short by cancellation as an empty answer. `make dev-swift-build` passed with `PRODUCT=RepoPrompt` and `PRODUCT=repoprompt-mcp`.
