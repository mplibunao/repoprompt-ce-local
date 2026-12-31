# Run ledger: an edited question goes to its chat's Oracle

Request: #791 · Plan: kept locally, accepted before the work started

With several Oracles, each one answers in its own chat, and these chats form a group. If the user edited a question in such a chat, the chat preset's model or the built-in chat model answered instead. This run makes the chat's own Oracle answer.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The edit | done | pair · Orchestrate 1/1 (#791): an edit goes to its chat's Oracle | `fix(oracle): send an edited question to its chat's Oracle` |

## 1. The edit

- Decision: only the edited chat's Oracle answers. The fork stores the correction and the new answer, and the original keeps its old answer. Source: request.
- Decision: the group's saved list names the Oracle, even if the settings or the preset name another model by now. Looking at the settings could send the edit to a model that never answered in this chat. Source: approved plan.
- Decision: an edit whose Oracle can't be found or used is refused before anything changes, and the draft stays open. Failing later would cost the history of a chat whose first question is edited. The app prints the refusal but doesn't show it. Source: approved plan.
- Decision: a chat without a group keeps the choice between the preset's and the built-in model. That includes the chat of a single Oracle, and the fork that an edit creates, because neither stores its Oracle. Source: approved plan.
- Decision: the edit's model is a parameter of its own in `sendMessage`. The existing override is for calls from outside the window. It skips saving the window's chat controls. Source: approved plan.
- Decision: the test lets the window have another built-in model by the time of the edit than the chat has saved. Before, it couldn't notice if the edit used the override. Source: orchestrator judgment.
- Decision: the tests lost what other checks already cover, and the four refused edits share one chat. The checks that the new messages have fresh IDs and that the mode stays the same are gone, too, although nothing else covers them. The edit hands over only the text, the chat and the Oracle. Source: refactor analysis.
- Decision: no shared helper looks up an Oracle's model for an edit and for a question to the group. They would share two arguments, and they handle a failure in different ways. Source: refactor analysis.
- The plan traced the branch before the reviews of the six Oracle fixes below this one. The functions it names are unchanged since then and moved by at most three lines.
- Evidence: two new tests cover the edit and the refusal. Seven parts of the change were switched off, in five runs, and the tests that cover them failed each time. Without the change, the built-in chat model got the edit. 209 tests in five suites pass, and the product builds.
- Review: two Oracles reviewed the change in five rounds and had no findings above a nit at the end.
- Not covered by a test: a preset with a model of its own. The code puts the Oracle first. A preset in a test would be written to disk. Source: approved plan.
- Known limit, older than this fix: if the picker changes in a chat that belongs to no agent, and an answered follow-up is edited before the chat is saved again, the fork opens with the chat's older saved model. In a group chat the right Oracle still answers. Source: review finding.
- Not checked yet in the debug app.
