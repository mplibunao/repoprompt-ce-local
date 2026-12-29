# Run ledger: a quit stops the Oracle and keeps its answer

Request: #551 · Plan: `551-quit-stops-the-oracle-2026-12-29.md`, a local working file

A quit left the Oracle's provider running, and the question and the answer were lost. The run stops every Oracle at a quit and saves what had arrived.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The quit | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(oracle): stop every Oracle at a quit and keep its answer` |

## 1. The quit

- Decision: a quit stops an answer through the same call as Stop, so it saves the question and the part that had arrived. A group also saves `cancelled` for each Oracle. A chat with one Oracle has no such mark, as after Stop. Source: approved plan.
- Decision: the quit waits until the providers have ended and the chats are saved, for 2 seconds at most. This wait runs beside the shutdown of the agents and the one of the model checks, which has a limit of 2 seconds too. So the longest quit stays the same. Source: approved plan, and orchestrator judgment for the place.
- Decision: a stream counts as live until its provider is disposed of. The disposal used to run in a task that nobody kept, so nothing could wait for it. Source: approved plan.
- Decision: when a running OpenCode or Grok Build answer is stopped, every call of `dispose()` now waits until the process has ended. Only the first call did, and at a quit that is not the one the quit waits for. Source: review finding.
- Decision: during a quit, no new turn or stream starts. Source: approved plan.
- Decision: the planned stop for the cleanup of a provider's own copy of the conversation is left out. No Oracle provider has such a cleanup, so it would have guarded nothing. Source: refactor pass.
- Decision: Context Builder's answer for a workspace that isn't active isn't saved, as after Stop. It has no chat until it's complete. Source: approved plan.
- Decision: at the limit, the quit goes on, and the log names what is left: a provider, a group or a chat save. Source: approved plan.
- Evidence: all 242 tests in the eight affected suites pass, and so do lint, guardrails and the `RepoPrompt` build. Six parts of the change were taken out one at a time, and each time the tests of that part failed: the stop at the quit, saving the text so far, waiting for the provider, waiting for the saves, refusing a late question, and Grok Build's second `dispose()`. The fix for OpenCode has no test of its own.
- Deferred: three narrow cases from the review stay as they are. If an OpenCode or Cursor answer completes at the moment of the quit, its process has already been told to end, but the quit doesn't wait for that. The code for it also serves Context Builder's discovery. If the quit comes in the few milliseconds in which Claude Code's process is being launched, the wait can end before that process is stopped. If Context Builder's answer for a workspace that isn't active completes at the moment of the quit, its save isn't waited for, as before.
- Not checked yet: the debug app, with the provider's own process ID.
