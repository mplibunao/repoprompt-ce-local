# An Oracle shows what it is doing

Request: #750 and #751 · Plan: none committed, the request gave the approach

I took a Claude Code Oracle that was thinking for a stuck one, because the app showed only a spinner and "answering" for more than seven minutes. An agent took a stopped answer for a finished one, because the list of chats didn't mention the stop.

A question can go to several Oracles at once. Each of them answers in its own chat, called a lane.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Show the thinking of a Claude Code Oracle | done | none, one agent in one thread | `fix(oracle): show "Reasoning" while a Claude Code Oracle thinks` |
| 2. Show the time | done | none | `fix(oracle): show how long an Oracle has been answering` |
| 3. Mark a stopped answer | done for lanes, not for a chat with one Oracle | none | `fix(oracle): mark an answer that was stopped before it finished` |
| 4. The warning in the Context Builder panel | done | none | `fix(context-builder): keep the MCP label while the follow-up is written` |

## 1. Show the thinking of a Claude Code Oracle

- Decision: the "Reasoning" chip appears when the thinking block starts, and not with its first text. The text can come seconds later, and some partial events have empty text. Source: request, and a recording of the CLI's events.
- Decision: the thinking comes from the partial events. The finished block has the same text again and counts only if the partial events had none. Source: recording.
- Decision: the answer still arrives whole when the CLI exits. The provider reports only the thinking earlier. Source: request.
- Decision: thinking text goes to the chat without the buffer that other providers' text passes through. The buffer empties only when more text arrives, so the chat would have shown the last sentences of the thinking only with the answer. Source: my own choice.
- Decision: the switch `ClaudeReasoningExtractionFeature` stays off. It keeps Claude's thinking out of Agent Mode, and an Oracle doesn't read it. Source: my own choice.
- Evidence: Claude Code 2.1.358 with the provider's output flags and one small prompt. `claude-fable-5-2` at `high` opened the block after 3.0 seconds and sent text from 4.5 to 17.7 seconds. `claude-opus-5-6` opened it after 2.1 seconds, sent three empty events, and sent text from 5.9 to 6.4 seconds. A large prompt wasn't recorded.

## 2. Show the time

- Decision: the time counts from the timestamp of the empty answer, which the chat adds when a request begins. The time goes on when the popover is closed and opened. Source: my own choice.
- Decision: only an answering row has a time. A lane that has ended keeps its text, also if somebody asks in that chat by hand later. Source: request, own review.

## 3. Mark a stopped answer

- Decision: only lanes are marked, from the outcome that each lane's chat already stores. A chat with one Oracle stores nothing about a stop: a cut-off text is saved like any answer, and a stop before any text removes the empty answer. Source: request.
- Decision: the list takes the outcome from the same file as the rest of the line. Source: my own choice.
- Decision: the reply to a follow-up uses the group reply's existing warnings, which don't change its status. Source: my own choice.
- Known and left: the mark in the chat goes away with the next question, because the outcome belongs to the latest request.
- Known and left: the list has only saved chats. During a group's first request, a lane that is still answering can be missing from it.

## 4. The warning in the Context Builder panel

- Finding: the run's settings are cleared when the discovery ends, but the MCP call keeps the tab until its plan is done. The panel still drew its label for the call, but the settings were gone. According to the code, the warning appears in every plan step that an MCP call starts. I saw it once in the app.
- Decision: the panel keeps the label and leaves out the token budget, which applies only to the discovery. Source: my own choice.

## Verification

- Evidence: all 293 app tests in 14 suites pass, among them four new ones. The app and `repoprompt-mcp` build, and lint passes.
- Evidence: each new test fails when its part of the change is switched off. Without the status in the list, a stopped, a failed and an answered lane all read "2 msgs". Without the check for the finished block, the thinking arrives twice.
- The stream in the test for item 1 is made up. It has the order of events from the recording.
- The debug app hasn't been checked, and the Context Builder panel has no test.
