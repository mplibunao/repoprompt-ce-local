# #585 · Keep the Claude handoff when Stop overtakes a steer

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Keep the handoff for the next message | Fixed | Codex | `fix(claude): clear only the handoff a message carried` |

## The missing handoff

Line numbers refer to `41d56e8e8`.

1. Claude accepts the first message without a handoff. The coordinator registers its turn
   (`ClaudeAgentModeCoordinator.swift:1998-2008`, `AgentTabSession.swift:1049-1052`).
   The runner then awaits a diagnostic event before reporting success
   (`ClaudeIntegratedAgentModeRunner.swift:230-238`).
2. A steer can proceed as soon as the turn registers (`AgentModeRunService.swift:955-959`).
   Changing permissions forces Claude to restart. If both attempts to resume fail,
   the app builds a handoff for the new conversation and stages it on the steer
   (`ClaudeAgentModeCoordinator.swift:955-956,1550-1573,1986`,
   `AgentModeViewModel.swift:19292-19306,19313-19354`).
3. While the steer waits to write, the runner reports success for the first message and clears the staged handoff
   (`AgentModeViewModel.swift:19363-19372`). That explains the false staging flag in
   `ClaudeProviderStartedTurnTests.swift:2563`. Stop resets the flag but can't
   restore a deleted transcript (`AgentModeRunService.swift:1060-1065`). The next
   message has no handoff at `ClaudeProviderStartedTurnTests.swift:2585`.

## Decision and evidence

Under #585, a write may clear only the handoff it sent. The coordinator
captures the pending handoff after the final prepend. Once Claude accepts the
write, it checks the text and the current handoff against that snapshot before
registering the turn. Provider selection before the first send (#477) is unchanged.

In the test, a gate delays the first result until the steer stages the transcript.
With a recording Claude process and the original app code, releasing that result
reproduced both failures. With the fix, the next message included that transcript
once. The regression passed alone and in 200 consecutive runs in one process.
All 77 tests in `ClaudeProviderStartedTurnTests` and `ClaudeIdleShutdownTests`
passed, as did formatting and lint.
