# Run ledger: steer Claude Code without interrupting it (issue 409)

Request: #409 · Plan: `port-2128-claude-steer-without-interrupt-2026-12-25.md`

Port upstream PR 2128, with its prerequisite upstream PR 2093, so a message sent to a running Claude Code agent (a *steer*) reaches it without interrupting the reply. The run also ends #409, where a steer sent about two seconds after a start is answered but the run ends `Failed`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Grouped results, and direct delivery in the runtime layer, unused | done | pair (Claude Code Opus) · Orchestrate 1/4: 2128 runtime layer, then engineer (Claude Code Sonnet) · Refactor 1/4: 2128 runtime layer | `fix(claude): accept a grouped result that names any of its messages`, `feat(claude): let the Claude Code runtime take a message during a reply` |
| 2. Safe early steer and settlement on the interrupt path | pending | | |
| 3. Direct delivery turned on | pending | | |
| 4. Contract document, review, validation, and live checks | pending | | |

Terms: the **coordinator** is the agent that assigned this port and decides for the owner. **A** is the run's current message and **B** the steer. **Direct delivery** writes B with `"priority": "next"` and doesn't interrupt. The **interrupt path** is the older way: interrupt A, then write B.

## Decisions for the whole run

- Decision: a steer that a prompt hook blocks in the middle of a turn ends the run `Failed`, as upstream does. One blocked in a turn of its own ends it `Completed` with the hook's notice as the reply. Source: coordinator.
- Decision: three parts that aren't in the upstream pull requests stay in the port: the wait before a steer is sent, the separation of two answers in one run, and keeping the text of a steer that wasn't sent. The differences table gives each reason. Source: coordinator.
- Decision: a steer no longer cuts a reply short. Source: coordinator.
- Decision: the wait before a steer is sent has a limit of 60 seconds. The app gives Claude Code's MCP servers 30 seconds to start (`MCP_TIMEOUT`), and Claude Code reports how it takes a steer only after that, so 60 seconds covers a slow start twice over. When the limit passes, nothing was written: the steer's text returns to the message box, an error row says why, and the run goes on with A and ends on A's outcome. This is what already happens when a send is refused before the write. Source: coordinator for having a limit that ends in a visible error; orchestrator judgment for the length and the path.
- Decision: the plan's work items 1 and 2 run as one item with two commits, because item 1 is one function in a file that item 2 also changes. Source: orchestrator judgment.

## 1. Grouped results, and direct delivery in the runtime layer

- Decision: the runtime contract gains `steeringSupport` and a `delivery` argument without default implementations, so an adapter or test double that forgets to forward them doesn't compile. Source: approved plan.
- Decision: a direct send to a dead, stopping, or failed process throws `processNotRunning`, and one to a live process that can't take it throws `steeringDuringReplyUnsupported`. Neither writes anything. Source: agent judgment.
- Decision: a hook's block notice rejects a steer only when it directly follows that steer's `completed` frame. Any other main-thread `started` or `completed` frame, main-thread activity, an approval request, or a result ends that position. In every other position the result that follows names the blocked message and settles it. Source: approved plan, from frames recorded on Claude Code 2.1.358, and a review finding for malformed `started` frames.
- Decision: a rejected steer shows the notice as an error row and fails at once, without waiting for Claude Code to report `idle`. Source: approved plan.
- Decision (refactor gate): one correlation operation, `rejectLastCompletedInput()`, finds and retires the rejected input. `finishAnswer(_:)` announces the end of an answer for both ways of matching results. One property holds the condition for sending. `command_uuid` is parsed once. Declined replacing the synthetic payload that a `started` frame passes to `observeActivity`, because it predates this port and matches upstream. Declined moving the end of an answer on the positional path behind the translation loop, because only versions without the lifecycle use that path and its order is tested. Source: refactor review, orchestrator judgment.
- Evidence: `ClaudeNativeTurnCorrelationTests` (17 tests) passed after the refactor. Before it, 11 related suites passed (160 tests), and so did `make dev-provider-test` (15 tests). `make dev-swift-build PRODUCT=RepoPrompt`, `make dev-format`, and `make dev-lint` passed. The agent broke the code six ways, and each break failed its test: the old "last of the list" rule, no membership check, direct delivery reported from the lower matching version, `.answerEnded` held back until `idle`, no hook rejection, and `priority` on standard messages.
- Evidence: a probe of the Claude Code 2.1.358 CLI with a blocking prompt hook showed `prevent_continuation` at the top level of the notice, and `kind` and `prompt_kept` inside `prompt_submit_outcome`, as the code reads them.
- Not tested: that a rejection doesn't wait for `idle`, because Claude Code doesn't report `idle` in the app's environment, and `.answerEnded` on the positional path.
