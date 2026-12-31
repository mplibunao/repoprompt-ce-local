# Run ledger for the numbers 0 and 1 in Claude Code tool input

Request: issue #783 · Plan: `issue-783-numbers-stay-numbers-2026-12-31.md`

When the app approves a tool call from Claude Code, it sends the tool's input back. It sent the numbers 0 and 1 back as `false` and `true`. This run ports the number handling of upstream PR 1286 (commit `70d2f9c6c`), with two differences.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Tell JSON numbers from Booleans in `ClaudeProviderJSONValue` | done | engineer · Orchestrate 1/1 (#783): numbers stay numbers | `fix(claude): keep the numbers 0 and 1 in tool input` |

## 1. Tell JSON numbers from Booleans in `ClaudeProviderJSONValue`

- Decision: port only the conversion in `init(any:)` and one test. The delegation scopes and the `session_admin` tool of upstream PR 1286 stay out. Source: issue #783.
- First difference from upstream: the exact cast `number as? Int` recognizes a whole number, and `Int(exactly:)` on the `Double` then catches long decimal literals that the cast refuses. Upstream tries `Int(value.stringValue)` first, and `stringValue` prints a `Double` with at most 16 digits. From 10^15 up to 2^52 a number with a fraction then loses the fraction, so 1234567890123456.5 becomes 1234567890123456. On December 31, 2026, a throwaway program converted 239,988 random numbers with the old code, the new code and upstream's code. Apart from 0 and 1, the new code gave the old result for all of them. Upstream's code gave another result for 20,918. Source: approved plan, after a finding in its review.
- Second difference from upstream: the `Bool`, `Int` and `Double` cases are gone. Upstream keeps them below the `NSNumber` case, where they never run, because Swift casts each of those types to `NSNumber`. The fault came from several cases that claimed the same value in an order that mattered. Source: approved plan.
- Decision: one test decodes a `can_use_tool` request and converts its input a second time, as the app does for its answer. It compares enum cases, because Foundation treats 1 and `true` as equal. Upstream's second test covers the assistant stream and isn't ported, because both kinds of message go through the same conversion. Source: approved plan.
- Decision: after the refactor review, the comment on the number case says why the type is checked first. Swift casts 0 and 1 to `Bool`, and `true` and `false` to `Int`. A flatter `if` chain and another test name were suggested and left out as matters of taste. A shared helper for the Boolean check was left out, because the check is one line and sharing it would add a dependency between modules. Source: refactor review.
- Evidence: with the old source, the new test fails because `limit` is `true` and `offset` is `false`. With the new source it passes. The provider suite passes with 17 tests. `ClaudeNativeApprovalAndResumeTests`, `ClaudeNativeTurnCorrelationTests` and `ClaudeProviderStartedTurnTests` pass with 99 tests together, and the app builds. The run didn't include a check in the debug app.
- Limit: the turn outcome (`ClaudeResultOutcome`) accepts only a Boolean `is_error`. The old conversion turned a numeric 1 into `true`, and the new one keeps it as 1. If Claude Code sent 1, a failed turn would show as completed, unless the message also had an error text or an error subtype. Every `is_error` value in the tests is a Boolean.
- Outside this item: `parseJSONRPCID` in `ACPAgentSessionController.swift` tests for `Int` before it tests for a Boolean, so it takes a JSON `true` as the request ID 1. This run didn't change it or file an issue for it.
