# Run ledger: Port upstream PR 1598, a cancelled Context Builder follow-up stops its provider

Request: #476 · Plan: `port-1598-cancel-reaches-provider-2026-12-26.md`

Re-implement one part of upstream PR 1598 (upstream commit `a19bbccff`) by hand, so that cancelling a Context Builder follow-up stops the provider that writes it, also when its tab belongs to a workspace the window isn't showing.

Base: `main` at `c7702a858`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. A cancelled headless follow-up stops its provider | done | engineer · Orchestrate 1/1: port 1598 headless cancel | `fix(context-builder): stop the provider of a cancelled follow-up`; `test(context-builder): check that a cancelled follow-up's stream has ended` |

Terms used below:

- The *follow-up* is the Oracle request that `context_builder` sends after its discovery has picked files.
- The *headless route* is the path a follow-up takes when its tab belongs to a workspace the window isn't showing. It runs through `OracleHeadlessRuntime.execute`.

## 1. A cancelled headless follow-up stops its provider

### The defect

- Evidence, before the change: on a debug build of `d5ece74bb`, I stopped the MCP client twice while the follow-up's `claude` was writing. It kept writing for 18.1 and 22.2 seconds, to the end of the answer, and the app logged `cancelled=false` both times. A third run without the stop returned its answer and saved the chat.
- Cause: `execute` stopped reading the stream and forgot its ID, but only a timeout cancelled the stream. The provider runs in its own task, so it never learned of the cancel.
- The route needs an MCP client that was bound to its tab before the window switched to a workspace that has the same folders loaded, or a switch between discovery and the follow-up. A comment on #476 has the corrected steps, because switching during discovery cancels the run.

### What changed

- Decision: `execute` requests the cancel of its own stream, by the ID it captured, when the cancelled call has ended. The request comes from the cleanup `defer` that was already there, where upstream added a cancellation handler around the task group. Upstream's handler doesn't wait for the group to end. The `defer` does, and it leaves 50 lines alone that already differ from upstream's. The live checks measure how soon the provider stops. Source: approved plan.
- Decision: the `defer` requests the cancel first. If the provider gave a handle for its conversation, it then requests cleanup of that conversation. Claude Code doesn't give a handle. Upstream PR 1598 starts the two separately, so their order isn't fixed there. Source: approved plan.
- Decision: `execute` checks for a cancel right after the task group, as upstream does. A cancelled read can end without an error, and the call would then report that the provider stopped before it finished. The client gets a cancel either way, but the tab would keep the false provider error. Source: approved plan.
- Decision: a timeout still keeps its partial answer. The distribution added that, and upstream PR 1598 doesn't have it. Source: #476.
- Left out of the port, because the cancel doesn't depend on them:
  - the retry of the workspace switch in the smoke flow (#331)
  - errors for a refused socket and for wrong stdio framing, in a module the distribution doesn't have
  - the size cap on `agent_run` replies
  - the worktree binding fields and their warning
  - the role prompt text about long-running commands, and its document
  - the test that aborts an Agent Mode run during discovery
- Decision: upstream PR 1927 later made the call wait for the provider to end, so that its host can release settings safely. The distribution has no such host, so that wait isn't ported. Source: approved plan.
- The change leaves the format and place of saved data alone.

### Tests

- Added to `OracleHeadlessRuntimeTests`: `testCancellingExecuteCancelsOnlyItsOwnStream` and `testCancelledReadIsNotReportedAsAnUnfinishedAnswer`. No test was renamed or removed.
- The first runs two calls at once and cancels one. It checks that only that call's stream is cancelled, that this stream refuses a chunk sent afterward, that the chunk isn't reported, and that the other call is still registered and returns its whole answer without a cancel.
- Evidence, before the change: both tests failed. In the first, the wait for the cancel ran out after 5 seconds and the list of cancelled streams was empty. In the second, the call reported `streamEndedWithoutProviderCompletion` instead of a cancel.
- Evidence, with one edit removed at a time: without the cancel in the `defer`, only the first test failed, on the missing cancel. Without the check after the group, both failed on the wrong error.
- Evidence, after the change: `OracleHeadlessRuntimeTests` passes 8 of 8, in seven runs. `MCPOracleCompletionPolicyTests` passes 6 of 6, so a cancelled `oracle_send` still leaves its chat turn running. `make dev-format`, `make dev-lint` and the app build pass.

### Reviews

- Two design reviews found the design sound and asked for changes to the plan. The late chunk went into the first test, because #476 asks for it. The live checks now write their proof of the route to disk before the client is stopped.
- Not applied, from the code review: a real provider error that arrives in the same instant as a cancel can still win, and the tab then stores that error. The fix would change how the task group returns its result. The error is a real one, the client still gets a cancel, and upstream has the same limit.
- Not applied, from the code review: the first test would hang if a cancelled call never returned. Its production sleep and stream both end on a cancel, and every failing run above returned.
- Applied, from the refactor pass: the second test no longer sets a timeout that its injected sleep ignores.
- Not applied, from the refactor pass: catching only `CancellationError` in both tests. The current form names the error that was reported instead, and the first test goes on to check the cancel.
- Applied, from the outside reviews, which found nothing else to change: the first test now checks that the cancelled stream refuses the late chunk, and that the other call is still registered before its last chunk. Without the cancel in the `defer`, that test still fails on the missing cancel. This ledger no longer promises when the cancel is sent or that the provider conversation is deleted.

### Limits

- `execute` requests the cancel when the call has ended and doesn't wait for the provider to stop. A new run that starts at once can overlap with the old process, as it can after closing a tab.
- An answer that completes in the instant of the cancel can be lost, as in upstream.
- A cancel leaves discovery's prompt and file selection in the tab. Whether they are still there after a relaunch depends on when the workspace is saved, which this port doesn't change.

### Deferred: live checks

These run on the debug build of the release candidate that takes this change, and their results go into its pull request description. Each uses one `rpce-cli-debug` chain that is bound to a tab of workspace A, switches the window to workspace B, and then calls `context_builder`.

1. Stop the client while the follow-up's `claude` is writing. The process is gone within 5 seconds, and the app logs `cancelled=true`.
2. Do the same while a second Oracle request runs in B. Only the first process stops.
3. Let the follow-up finish. The client gets the answer, and A's tab has a chat with it.

## Findings outside the port

- Finding: cancelling `oracle_send` or `ask_oracle` leaves the provider running, on a different path. Filed as #503.
- Finding: a confirmed workspace switch doesn't stop a headless follow-up, although the dialog counts it as an active session. `ContextBuilderAgentViewModel.cancelAllActiveRuns` doesn't reach that call. The client still gets its answer, and upstream has the same code. Filed as #505. Source: read in the code.
- Finding: Cancel in the MCP Server popover probably can't stop `context_builder` once its discovery has called a tool, because the popover knows only the tool that started last. Filed as #506. Source: read in the code.
- Finding: when a chat turn ends with an error or a cancel, `OracleViewModel.sendMessage` clears the chat's streaming state without checking that the turn is still the current one. A turn started in the same chat just before that could lose its state. Filed as #507. Source: read in the code, not reproduced.
