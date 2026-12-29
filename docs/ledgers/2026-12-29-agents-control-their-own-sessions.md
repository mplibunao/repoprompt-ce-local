# Run ledger: agents control only the sessions below their own

Request: made directly, without an issue · Plan: none, split off from the change that keeps an agent's tools in its own tab

An agent can stop, clean up, steer, cancel, answer or resume only sessions that it started, and those below them.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The rule | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(mcp): let agents control only the sessions below their own` |

## 1. The rule

- Decision: `steer`, `cancel` and `respond` of `agent_run`, and `stop_session` and `cleanup_sessions` of `agent_manage`, work for an agent only on sessions below its own. Those are the sessions that it started, and those below them. Source: request.
- Decision: the agent's own session isn't one of them. These operations are for working with other sessions. Source: orchestrator judgment.
- Decision: `extract_handoff` with `include_file_contents` works for an agent only on its own session and those below it. It checks after the permission that the tab on screen still has the same session. A handoff without file contents, `get_log`, `wait` and `poll` work as before. Source: request, and a review finding for the second check.
- Decision: the tools check the session after they have found it and before they do anything with it, so the check and the operation can't mean different sessions. Source: orchestrator judgment.
- Decision: `cancel` stops what the session was doing when the call arrived: its run, a start that was still pending, or, with neither, a pending follow-up. It compares this with the session after its last wait, right before it fixes the target of the stop. Work that began in between goes on. Source: request, after two existing tests and review findings.
- Decision: if a pending start or follow-up became its run during the call, `cancel` stops that run. A start's ticket records its run. A follow-up is matched by the owner that prepared it, by its queued message, or by the queue ID of its Codex message. Source: request, and review findings.
- Decision: right before the stop, `cancel` compares the session, its control and its run once more, because the progress messages can wait, too. Source: review finding.
- Decision: a cancel that stops nothing says so in `status_text`. If work is active, including a pending follow-up, the answer says to call cancel again. The text that agents read shows that field, but not `warning`. An idle session and one without a live handle get an error, as before. Source: request, and orchestrator judgment for the field.
- Decision: `stop_session` acts on what the session runs after the check, also on a run that began during it. It cancels an active run, or ends the agent process of an idle session. That fits the operation, which is for the whole session, while `cancel` is for one run. Source: request.
- Decision: `cleanup_sessions` deletes eligible sessions. It skips an existing session outside the agent's tree with the reason `not_below_caller`, and an ID that it can't find with `already_absent`. A result with a `not_below_caller` is `partial`, and that session isn't offered for a retry. Sessions in the tree still go through the checks on origin, activity and other windows. Source: orchestrator judgment, and a review finding for the wording.
- Decision: `cleanup_sessions` decides once for the whole list which sessions are in the tree, before it deletes one, because deleting a session cuts off the ones below it. Source: orchestrator judgment.
- Decision: `cleanup_sessions` closes only the tab of the session that it deletes. Closing a chat in the sidebar still takes the chats below it along. Source: review finding.
- Decision: if a session's tab is closed or its chat hasn't loaded yet, the parent comes from the chat's file, because the window's session tree doesn't have it. Source: orchestrator judgment, and a review finding for the chat that hasn't loaded.
- Decision: an agent whose own session can't be found gets an error. Source: the same rule as for `create_session`.
- Decision: an agent can resume only sessions below its own, in any window. For another chat, it asks the user. Source: request.
- Decision: `resume_session` checks this before it sets anything up, so a chat that it refuses stays as it was. Source: request.
- Decision: a resume records no parent, because a session that an agent may resume already has one. Source: request.
- Decision: a resume doesn't mark a chat as started over MCP, for any client, so `cleanup_sessions` doesn't delete a chat that a person started. `steer` already leaves the mark alone when it takes up a chat again. Source: request.
- Decision: `agent_explore` stays as it is. It accepts only the caller's own Explore sessions already. Source: orchestrator judgment.
- Known limit: once its control has ended, a top-level chat that a person created and the command line resumed can be archived automatically by the sidebar, and its execution location can be changed.
- Known limit: a session counts as the agent's only if the window that the call names knows every session between the two. If one of them is deleted, the agent can't reach the ones below it. If one is only a saved chat without a tab, `cleanup_sessions` finds the ones below it only when the list has both IDs.
- Known limit: a chat that continues another one, such as a fork, doesn't get the sessions that the first one started.
- Known limit: for the allowed `cancel`, `respond` and `stop_session`, the tests only show that the call isn't refused. The live check looks at a cancelled run, an answer and the status of the process after a stop, each on a child of the agent.
- Known limit: a follow-up that can't be matched, such as a Claude turn that waits to be taken up, goes on if it begins while `cancel` waits. Before this change, `cancel` stopped it. The answer says to call cancel again.
- Known limit: when a turn ends right after a Codex message was queued behind it, the message's own submission can still clear the pending flag. `cancel` doesn't see the follow-up at that moment and leaves it alone. If the follow-up's run begins while `cancel` waits, the answer says to call cancel again.
- Known limit: in three cases, `cancel` leaves work running, as it did before this change. An earlier result can hide a live run, for example after `/compact`, and `cancel` then fails with that result's status. A steer that is taking up a saved session still sends its message after a cancel. So does a queued Codex message whose run begins after the cancel. #721 is about these three.
- Known limit: a second message can wait at Codex's dispatch gate and take a startup ticket while the turn's result is still being published. If `cancel` came for the queued message before that, it leaves the run of that message alone, because a stop would end the other start too. The answer says to call cancel again. This order is only read from the code.
- Known limit: no test replaces the session object during a cancel, lets a queued Codex message take the ticket while another start is being prepared, or cancels a run that has no attempt. No test lets a follow-up that can't be matched become its run, or begins a later run after a queued Codex message. No test shows that an agent gets the refusal, and not the error for an expired handle, for a session that is outside its tree and has no live handle. For all of these, the rule is only read from the code.
- Evidence: seven new tests and two older ones cover the rule, a handoff's files, a resume, a cleanup after a resume, and `cancel`. For `cancel`, they change the session at each point where the call waits. All nine pass.
- Evidence: each of the 26 parts of the change was removed on its own, and each removal fails at least one of these tests.
- Evidence: all 454 tests pass in the suites that control, start or clean up sessions, and the product builds.
- Not checked yet: the debug app.
