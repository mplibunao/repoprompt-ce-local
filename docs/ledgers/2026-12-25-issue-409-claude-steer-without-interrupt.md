# Run ledger: steer Claude Code without interrupting it (issue 409)

Request: #409 · Plan: `port-2128-claude-steer-without-interrupt-2026-12-25.md`

Port upstream PR 2128, with its prerequisite upstream PR 2093, so a message sent to a running Claude Code agent (a *steer*) reaches it without interrupting the reply. The run also ends #409, where a steer sent about two seconds after a start is answered but the run ends `Failed`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Grouped results, and direct delivery in the runtime layer, unused | done | pair (Claude Code Opus) · Orchestrate 1/4: 2128 runtime layer, then engineer (Claude Code Sonnet) · Refactor 1/4: 2128 runtime layer | `fix(claude): accept a grouped result that names any of its messages`, `feat(claude): let the Claude Code runtime take a message during a reply` |
| 2. Safe early steer and settlement on the interrupt path | done | pair (Claude Code Opus) · Orchestrate 2/4: 2128 safe early steer, then engineer (Claude Code Sonnet) · Refactor 2/4: 2128 early steer | `fix(claude): keep a steer sent right after a start from failing the run` |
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

## 2. Safe early steer and settlement on the interrupt path

- Decision: before a steer is sent, the flush waits until the run's first message is registered and Claude Code has reported how it takes a steer. Only then does it protect that message's turn and interrupt it. This is the fix for #409: before, the steer claimed protection while there was no turn to protect, so the first message's forced failure became the run's outcome. Source: approved plan.
- Decision: the 60-second limit covers both parts of the wait and starts when the flush begins to wait for that steer. When it passes, every steer queued for the run returns to the message box in order, with one error row, because the others would wait for the same process. Source: agent judgment.
- Decision: when no flush can send a queued steer, its text returns to the message box. That covers an `agent_run` steer whose flush can't start and a flush that ends without a successor. Without this rule a queued steer would keep the run open. Source: approved plan.
- Decision: a steer that Stop or a newer run overtook before anything was written returns to the message box. This also applies when `agent_run` control is shut down, where queued steers aren't returned. Source: approved plan, agent judgment.
- Decision: one rule, `attemptSettles`, decides when a run ends, for completions and for the check after a flush. A run with an answer stays open while one of its own steers is queued or being sent. A protected turn doesn't hold it. Source: approved plan.
- Decision (refactor gate): the wait before an interrupt no longer changes the queue, and one local function returns the steers wherever the flush gives up. The protection claim works on the head of the queue without repeating its caller's checks. The two settlement events share their check. Source: refactor review.
- Decision (refactor gate): one check that a flush still owns the head of the queue, and removing a queue loop in `acceptClaudeHostTurn` that nothing needs any more, move to item 3, which rewrites both places. Declined computing the protected turns of a completion once instead of twice, because that duplication is older than this port. Source: refactor review, orchestrator judgment.
- Decision (refactor gate): declined refusing a steer when Claude Code turns out to be ready on a check that comes just after the limit. The limit exists to end a stuck wait, and sending the message is better for the user than returning it. Source: orchestrator judgment.
- Evidence: `ClaudeProviderStartedTurnTests` (22 tests) and `ClaudeNativeTurnCorrelationTests` (17 tests) passed, with four new tests: an early steer, a steer that can't be sent after the first answer, a steer past the limit, and Stop while a steer is prepared. Nine more suites passed, among them the ACP runner, provider retirement, and composer submission. The product build, `make dev-provider-test`, `make dev-format`, `make dev-lint`, and `make guardrails` passed. The agent broke the code seven ways, and each break failed its test. Without the wait for a registered turn, the run ended `Failed`, as in #409. After the refactor, both named suites and the product build passed again.
- Known gap, older than this port: when a window closes, a steer that is already being sent can still be written before the run is cancelled. Closing it needs a change to the shared send or teardown order. Source: review finding, orchestrator judgment.
- Known gap, older than this port: on the interrupt path, a send that fails because the process has just ended counts as possibly written, so the run ends `Failed`. Source: review finding, approved plan.
- Not tested: the returned text when an `agent_run` steer's flush or a successor flush can't start, and the log line at the limit.
