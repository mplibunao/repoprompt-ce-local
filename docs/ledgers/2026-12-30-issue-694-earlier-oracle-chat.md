# Run ledger: a hint about an agent's earlier Oracle chat

Request: #694 · Plan: kept locally, accepted before the work started

After a relaunch, Stop or a workspace switch, an agent's session goes on in a new run. If its next question has no `chat_id`, that run starts an empty Oracle chat, and nothing told the agent so. The fix was written first. This run then reviewed, tested and committed it.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The hint | done | pair · Orchestrate 1/1 (#694): a hint about an earlier Oracle chat | `fix(oracle): tell an agent's new run about its earlier Oracle chat` |

## 1. The hint

- Decision: a reply of `ask_oracle` that started a chat, and `oracle_chat_log` in a run without a chat, name the newest chat of an earlier run of the same agent session in the same tab. A run gets one hint in total, and the window remembers that only in memory. Source: request and approved plan.
- Decision: only chats in the window's list count. The plan also searched all saved chats, for about 105 source lines. The smaller version was chosen. Source: orchestrator judgment.
- Decision: a fork isn't named until the agent has continued it. It can hold the user's own questions and lack the agent's later ones. The plan had included such forks. Source: review finding.
- Decision: a chat that is empty, still answering or without a file isn't named. A group is named by its first chat, and only if all of its chats can be used. Source: approved plan. Until the review, only the group's newest chat had to have messages, so the hint could name a first chat that the user had emptied. Source: review finding.
- Decision: a question starts a chat if its chat has no messages before it is sent. A question to a group that already exists never starts one, even if the user has emptied it. A question with `new_chat: true` or a `chat_id` gets no hint, and neither does `oracle_send`. Source: approved plan, and orchestrator judgment for the test on messages.
- Decision: both texts give the full ID, because two chats can share a short one. The advertised tools and schemas don't change. Source: approved plan.
- Decision: the reply says that the new chat doesn't include the earlier conversation, because that is the reason to go back. The error of `oracle_chat_log` says "read or continue", because it uses up the run's only hint. Source: review finding.
- Decision: an empty line separates the hint from a single Oracle's answer, as in the replies of `context_builder`. Some clients join the text blocks of a reply, and the hint then ran on in the answer's last line. Source: the check in the debug app.
- Decision: the hint decides with the same rules as a question with a `chat_id` whether the agent may continue a chat, so the two can't drift apart. Source: refactor analysis.
- Decision: the test for the hint now asks in an existing chat while the run still has its hint. Before, the hint was used up at that point, so the test couldn't notice if an existing chat were treated as new. Source: refactor analysis.
- Deferred: the line that marks a hint is written in three places of `ToolOutputFormatter.swift`, two of them older than this fix. Source: refactor analysis.
- Evidence: three new tests cover the hint, the chats that it leaves out, and its place in the reply. 26 parts of the change were switched off, never two at once that the same test covers, and at least one of the tests fails without each. 213 tests in six suites pass, and the product builds.
- Evidence: before this run, all 405 tests in 16 suites passed on build 90, together with the other five Oracle fixes of this stack.
- Review: two Oracles reviewed the change three times and had no findings above a nit in the code at the end. After the refactoring, both confirmed that behavior was unchanged.
- Known limit: if the earlier chat exists only on disk, there is no hint.
- Known limit: if the export of a reply fails, the hint is used up. The next question goes on in the new chat. Source: review finding.
- Known limit: a chat whose messages were deleted one by one while another chat was in front can still count as having messages until the list is read again, and the hint can then name it. The count is older than this fix, and other parts of the app use it, too. Source: review finding.
- Known limit: if a run's first question fails, the agent gets no hint. The failed call has no reply, and the next question finds the new chat.
- Not covered by a test: the window forgets a closed tab's run.
- Evidence: in the debug app, ten steps passed with four real relaunches: one and two Oracles, both tools, `new_chat: true`, a second tab and a fork.
- Not checked yet in the debug app: the empty line, and a group whose first chat was emptied. Both were changed after that check.
