# Run ledger: an Oracle chat and its fork

Request: #645 · Plan: kept locally, accepted before the work started

A fork has the message IDs of its original. Parts of the app looked a message up by its ID alone and found the chat that had loaded last. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. One chat for each lookup | done | pair · Orchestrate 1/1 (#645): an Oracle chat and its fork | `fix(oracle): keep a chat and its fork apart` |

## 1. One chat for each lookup

- Decision: an answer is found in the chat it was asked in, for a group's result and for the save after a Context Builder timeout. Source: approved plan.
- Decision: each message holds the only copy of its reasoning, and the popover reads it from the chat it belongs to. Reasoning stays out of saved files. Source: approved plan.
- Decision: a fork starts with the messages in memory, because the saved text has no reasoning. A chat that is read from its file again keeps the reasoning of unchanged answers. Source: approved plan.
- Decision: the plan's pin for a new fork isn't needed, because the switch to the fork pins it before anything can unload it. A fork of an agent's chat isn't switched to, and its own first save would unload it, so it counts as recently shown instead. Source: orchestrator judgment.
- Decision: message IDs and the file format stay, so chats that already share IDs work. Source: approved plan.
- Decision: a fork no longer loads its messages after it appears, so an edit of an earlier message reaches the fork before the window can show another chat. Until now, the edit stayed open in that case. Two tests that interrupted the load changed with it: `testMiddleEditIsSavedInAForkOrStaysPending`, now `testMiddleEditIsSavedInAForkEvenIfTheWindowMovesOn`, and `testForksStartedTogetherAreBothOnDisk`. Both had failed in the first full run. An edit still stays open if the window moves on while the original is saved, and `testEditStaysPendingWhileTheOriginalIsBeingSaved` covers that. Source: orchestrator judgment, after a failed test.
- Decision: the reasoning button keeps what #760 added while this work was open: it shows from the start of the model's thinking, with the time. Source: rules for the move onto build 90.
- Decision: whether an answer was cut off is still looked up in all chats. A fork has no result status, so a lookup in its own chat alone would hide "Stopped before it finished". Source: orchestrator judgment, on a review finding.
- Decision: the test for an edit of an earlier message no longer pins the fork, because the app has to keep the fork's messages in memory by itself. The reasoning test also checks that a copy that has left memory shows no text, so a lookup that falls back to the other chat would fail it. Source: refactor analysis.
- Deferred: `forkChatSession`, `showForkInPopover` and `editAndResendMessage` each decide for themselves where a fork opens. The code for the MCP chat log could be shorter. `reloadSessionFromMemory` finishes messages that are finished already. All of it is older than this fix. Source: refactor analysis.
- Evidence: three new tests cover a group's result, the save after a timeout, and the reasoning. Nine parts of the change were switched off one at a time, and at least one of the tests fails without each. 277 tests in nine suites pass, and the product builds.
- Evidence: before this run, all 405 tests in 16 suites passed on build 90, together with the other five Oracle fixes of this stack.
- Review: two Oracles reviewed the change twice and found no fault in its behavior. Four leftovers of the old copy of the reasoning, three of them comments, were cleaned up. A refactor analysis by both found nothing structural left to do.
- Known limit: the wait for a Context Builder answer still finds it by its ID alone. The fork button appears only when the answer is complete.
- Known limit: if the window shows another chat while the original is being saved, the new fork is never shown. It leaves memory after its own save and loses its copy of the reasoning. The original keeps its copy. Source: review finding.
- Known limit: the copies that an agent session's handoff makes of its Oracle chats have no reasoning.
- Evidence: in the debug app, a finished answer was forked while the second Oracle still answered, and both results stayed, also after a workspace switch and a relaunch. The reasoning was the same in both chats and stayed in the original after the copy was deleted. An edit of an earlier message reached its fork.
