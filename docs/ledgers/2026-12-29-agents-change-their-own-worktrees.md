# Run ledger: agents change only the worktrees of their own sessions

Request: made directly, without an issue · Plan: none, split off from the change that keeps an agent's tools in its own tab

An agent can change the worktree only of its own session, sessions that it started, and those below them. For another session, it has to ask the user.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The rule | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(mcp): let agents change only their own sessions' worktrees` |

## 1. The rule

- Decision: `create`, `bind`, `select` and `unbind` of `manage_worktree` are refused when the `session_id` is neither the agent's own nor below it. The sessions below it are those that it started, and those below them. Source: request, and review findings.
- Decision: the dispatcher asks before it binds the agent's run in the window that the call names. The check only reads, so a call that it refuses leaves that window as it was. When the tool itself refuses a call later, the run may already be bound there. Source: review findings.
- Decision: the existing check on the repository's folder stays as it is. A run's grant covers the folders of its own workspace, so an agent binds worktrees for its children there. For a child in another project, the run needs a grant for that project's folder, and `agent_run` `start` works only in the agent's own workspace. Source: request, after review findings.
- Decision: the agent is the one whose run makes the call, read from the window of that run. A tab or window in the call only says where the work goes. Source: review finding.
- Decision: a call with the agent's own session follows the rule for the agent's own tab. A call that names another tab or window with it is refused. Source: review finding.
- Decision: a session counts only in a window that has it. Source: review finding.
- Decision: `agent_manage` `create_session`, `resume_session` and `list_sessions` find the agent in the same way. If its session can't be found, they fail and say how to go on. `list_sessions` always lists only the agent's own children. Source: review finding.
- Decision: `resume_session` records the agent as the parent only after the resume succeeded. A session that already has a parent keeps it. This holds for this commit only: the next one limits a resume to sessions below the agent's own and removes the parent assignment. `create_session` records the parent first, and discards the new session if a later step fails. Source: review findings.
- Decision: the parent of a session that an agent starts with `agent_run` `start` is the agent's own session. The tool doesn't look up a parent in the window that the call names. Source: review finding.
- Decision: an agent can't use `agent_run` `start` in a window that shows another workspace. The refusal comes before anything is created there, and names `create_session` and `steer`, which work there. A second window with the agent's own workspace is allowed. The child there inherits the agent's worktree and has no review source from the agent's tab. Source: request for the refusal, orchestrator judgment for the rest.
- Decision: `create_session`, `resume_session` and `agent_run` `start` check whether the agent may start sessions on its own session, in the window of its run. A sub-agent may not, whatever window it names. Neither may an agent whose own session can't be found. `agent_explore` has its own check, and `list_sessions` needs none. Source: request.
- Decision: the merge operations of `manage_worktree` are refused with a `session_id` when the agent's tab has no session on record. Source: review finding.
- Known limit: a session counts as the agent's only if the window that the call names knows every session between the two.
- Evidence: `testAnAgentChangesTheWorktreeOnlyOfItsOwnAndStartedSessions`, `testASubAgentStartsNoSessionInAnyWindow` and `testAnAgentsChildHasItsParentAndWorktreeInBothWindows` pass. In the third one, a child started in the agent's own window and one started in a second window both have the agent as parent and the agent's worktree as folder. The test replaces the provider, so no agent process starts.
- Evidence: each of the 13 parts of the change was removed on its own, and each removal fails at least one of these tests. Without the agent as parent, or without the check for a second window, an existing later check refuses the start.
- Evidence: 495 of the 496 tests pass in the suites that start sessions or change worktrees, and the product builds. The other one, `testSwitchingWorkspacesSavesAMessageSentJustBefore`, has a known timing fault (#717). It passed in the next run of the same suite.
- Known fault: the first two tests failed at random in 3 of 17 runs, because a new connection can lose its tab during its first call (#718). The fix for #718 is a change of its own.
- Not checked yet: the debug app.
