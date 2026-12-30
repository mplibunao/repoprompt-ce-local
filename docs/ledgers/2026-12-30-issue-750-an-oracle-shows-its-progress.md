# An Oracle shows what it is doing

Request: #750 and #751 · Plan: none committed, the request gave the approach

I took a Claude Code Oracle that was thinking for a stuck one, because the app showed only a spinner and "answering" for more than seven minutes. An agent took a stopped answer for a finished one, because the list of chats didn't mention the stop.

A question can go to several Oracles at once. Each of them answers in its own chat, called a lane.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Show the thinking of a Claude Code Oracle | done | none, one agent in one thread; two reviews | `fix(oracle): show "Reasoning" while a Claude Code Oracle thinks`, `fix(oracle): keep the thinking of two attempts apart` |
| 2. Show the time | done | none | `fix(oracle): show how long an Oracle has been answering` |
| 3. Mark a stopped answer | done for lanes, not for a chat with one Oracle | none | `fix(oracle): mark an answer that was stopped before it finished`, `fix(oracle): list a group that is answering in another window` |
| 4. The warning in the Context Builder panel | done | none | `fix(context-builder): keep the MCP label while the follow-up is written` |

## 1. Show the thinking of a Claude Code Oracle

- Decision: the "Reasoning" chip appears when the thinking block starts, and not with its first text. The text can come seconds later, and some partial events have empty text. Source: request, and a recording of the CLI's events.
- Decision: the thinking comes from the partial events. The finished block has the same text again and counts only if the partial events had none. Source: recording.
- Decision: the answer still arrives whole when the CLI exits. The provider reports only the thinking earlier. Source: request.
- Decision: thinking text goes to the chat without the buffer that other providers' text passes through. The buffer empties only when more text arrives, so the chat would have shown the last sentences of the thinking only with the answer. Source: my own choice.
- Decision: the switch `ClaudeReasoningExtractionFeature` stays off. It keeps Claude's thinking out of Agent Mode, and an Oracle doesn't read it. Source: my own choice.
- Decision: a `redacted_thinking` block starts the chip too, and the popover doesn't promise text, because some blocks have none. If the provider retries, a blank line separates the thinking of the two attempts. Source: review findings.
- Known and left: if the CLI replaces or retracts an attempt, its thinking stays in the chip. A later event that repeated an earlier thinking block would show it twice, which the recording doesn't have. Source: review findings.
- Known and left: each piece of the thinking updates the chat at once, up to 24 times in half a second in the recording. The cost on a long think wasn't measured. Source: review finding.
- Evidence: Claude Code 2.1.358 with the provider's output flags and one small prompt. `claude-fable-5-2` at `high` opened the block after 3.0 seconds and sent text from 4.5 to 17.7 seconds. `claude-opus-5-6` opened it after 2.1 seconds, sent three empty events, and sent text from 5.9 to 6.4 seconds. A large prompt wasn't recorded.

## 2. Show the time

- Decision: the time counts from the timestamp of the empty answer, which the chat adds when a request begins. The time goes on when the popover is closed and opened. Source: my own choice.
- Decision: only an answering row has a time. A lane that has ended keeps its text, also if somebody asks in that chat by hand later. Source: request, own review.

## 3. Mark a stopped answer

- Decision: only lanes are marked, from the outcome that each lane's chat already stores. A chat with one Oracle stores nothing about a stop: a cut-off text is saved like any answer, and a stop before any text removes the empty answer. Source: request.
- Decision: the list takes the outcome from the same file as the rest of the line. While the group is running, that file can still have the outcome of the request before. If another window runs the group, the list says so instead of giving an outcome. While this window saves the group, the list takes the outcome from the window's own row. Source: review findings.
- Decision: the notes speak of the group's last request and say that an answer may be missing or cut off. A question asked by hand in a lane's chat doesn't clear the outcome, so the chat can have a complete answer after it. Source: review findings.
- Decision: the reply to a follow-up uses the group reply's existing warnings, which don't change its status. Source: my own choice.
- Known and left: the mark in the chat goes away with the next question to the group, because the outcome belongs to the group's latest request. A question asked by hand in that chat leaves the mark.
- Known and left: for a group in another window, the list can't say which lanes have ended, and the Oracle pill shows no time.
- Known and left: the list has only saved chats. During a group's first request, a lane that is still answering can be missing from it.

- Decision: this change goes on top of the one for #141, because both add lines at the same places in `OracleViewModel+Groups.swift`. Both sides stay. The outcomes are read before the chats get their new run. Source: request.
- Finding: the change for #141 forgets a window's last turn of a group once every chat has it saved. Only the ended status in the Oracle pill depends on that turn. The list, the mark in the chat, the line in the reply and the time don't use it. Source: own review.
- Known and left: if an agent in one window reads a lane's chat before another window has saved the group, the mark can be missing under a cut-off text there. #742 has the cause.

## 4. The warning in the Context Builder panel

- Finding: the run's settings are cleared when the discovery ends, but the MCP call keeps the tab until its plan is done. The panel still drew its label for the call, but the settings were gone. According to the code, the warning appears in every plan step that an MCP call starts. I saw it once in the app.
- Decision: the panel keeps the label and leaves out the token budget, which applies only to the discovery. Source: my own choice.

## Verification

- Evidence: all 295 app tests in 14 suites pass, among them six new ones. The app and `repoprompt-mcp` build, and lint passes.
- Evidence: twelve parts of the change were switched off, one at a time, and each time the test for that part failed. Without the status in the list, a stopped, a failed and an answered lane all read "2 msgs". Without the check for other windows, the list gives the stop of the request before. Without the check for the finished block, the thinking arrives twice.
- Evidence: on top of the change for #141, all 344 tests in 17 suites pass, the app and `repoprompt-mcp` build, and lint passes. An agent's next run that continues a stopped group by its chat ID gets the line about the stop. Without that line, the test fails for `oracle_send` and for `ask_oracle`. The other eleven parts weren't switched off again, because their code didn't change.
- The streams in the tests for item 1 are made up. One has the order of events from the recording. The other has the thinking only in the finished block, which the recording doesn't have.
- The test for another window adds the group to the running groups that all windows share. It doesn't open a second window.
- The blank line between two attempts and the chip for a `redacted_thinking` block have no test.
- The debug app hasn't been checked, and the Context Builder panel has no test.
