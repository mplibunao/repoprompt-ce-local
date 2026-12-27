# Keep an Oracle call's answer when the window switched workspaces

An Oracle call could finish and still fail with `missingExactQuery`, because its chat was unloaded before the call read the answer (#549).

| Item | Outcome | Commit |
| --- | --- | --- |
| Leave pins to their holders across a workspace switch | done | Keep an Oracle answer after a workspace switch |

## Cause

A call pins its chat until it has read the answer, and a pinned chat isn't unloaded. Pins are counted per chat. A workspace switch cleared all counts while calls from before the switch were still running:

1. A call runs on a chat, and the window switches to another workspace and back.
2. A second call starts on the same chat and pins it.
3. The first call ends and releases its pin. The switch had already cleared that one, so the release removes the second call's pin.
4. Any unload before the second call reads its answer now drops the chat's messages.

## Decision

A workspace switch no longer clears the counts, and every holder releases its own pin. I didn't port upstream PR 2012, which protects a chat while its answer is being finalized. That helps a caller without a pin, and there is none here: with constant unloads, `oracle_send` from another tab and another workspace, and both turns of a group, kept every answer.

## Every pin has a release

| Holder | Release |
| --- | --- |
| A single Oracle call, `tool_chatSend` in `OracleViewModel+MCP.swift` | `defer`, so on every way out |
| A group, `pinOracleGroup` in `OracleViewModel+Groups.swift` | when preparing it fails, when a stop arrives before it starts, when the run throws, or when its result is settled |
| Context Builder's single follow-up in `ContextBuilderAgentViewModel.swift` | `defer` |
| A chat switch, `switchToSession` in `OracleViewModel.swift` | `defer`. It used to skip the release after a workspace switch, because the count was already gone |
| The transcript view, `ChatMessagesView.swift` | when it disappears, and when it shows another chat. I mounted it in a hidden window to check: it gave back its own pin after a workspace reload, and also when it was shown and hidden at once |
| The popover, `AgentOraclePill.swift` | when it closes, when its view disappears, when the workspace changes, and when another chat replaces it. The pin taken while it looks up a chat has a `defer` |

A release after the switch also unloads chats, as it did before this change. It only looks at the chats of the workspace that is open now, and keeps the current, streaming, pinned and recently shown ones. While the new workspace is still loading there is no current chat, and then it does nothing.

## Tests

`testPinsFromBeforeAWorkspaceSwitchLeaveTheNextAnswerReadable` in `MCPOracleCompletionPolicyTests` runs the sequence above. Before the change, the second call failed with `missingExactQuery`. With only the counts kept and the chat switch still skipping its release, it failed because the opened chat stayed pinned.

An unload has to land between the end of the answer and the read. A real save of the chat usually completes too late for that, so the test ends another chat's call at that moment.
