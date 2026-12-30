# Run ledger: an agent's tools work in its own tab

Request: none · Plan: approved before the work started, kept locally

An agent's tools work in its own tab. A call that names another tab is refused.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The refusal | done | none, written by the orchestrator; pair, one for the reviews and two for the refactor passes | `fix(mcp): keep an agent's tools in its own tab` |

## 1. The refusal

- Decision: a call of an agent's run may name only the run's own tab and window. The call is refused otherwise. This covers `manage_selection`, `workspace_context`, `prompt`, `get_file_tree`, `get_code_structure`, `read_file`, `file_search`, `apply_edits`, `file_actions`, `git`, `manage_worktree`, `oracle_chat_log`, `ask_oracle`, `context_builder`, `ask_user`, `set_status`, `share_thoughts` and `wait_for_next_user_instruction`, and `extract_handoff` of `agent_manage` with `include_file_contents`. Source: approved plan, review findings for the last five tools, and a request for `extract_handoff`.
- Decision: the reading tools refuse too, also for files of a project in another window. The same file can have another content in another checkout, and the agent wouldn't notice. Source: request.
- Decision: Context Builder's own agent follows the same rule. Source: request.
- Decision: the refusal says what works: leave out `context_id`, `_tabID` and `_windowID`, ask the user to add a folder, or use the shell. Source: request.
- Decision: the check runs once, in the dispatcher, before it looks up or binds the tab or window in the call. A refused call doesn't change any state. The plan had the check in the lookup of a call's tab, which comes after that. Source: review finding.
- Decision: a second window that shows the agent's workspace is refused as well. The call works without the window, and the refusal says so. Source: orchestrator judgment.
- Decision: an agent's connection stays in the window of its run. A call that names another window, such as `history` or `agent_run`, runs there, and calls before, after or beside it don't follow. This also ends the known limit in the ledger for `ask_oracle`. Source: review finding.
- Decision: the dispatcher compares the window, and the step that binds the run's tab doesn't. `agent_run` `start` with the `_windowID` of another window needs the agent's tab bound there to check its caller. Source: orchestrator judgment, after a review finding.
- Decision: `context_builder` looks for the agent's tab in its own window first, because a call such as `history` leaves the agent's tab bound in the named window as well. Source: review finding.
- Decision: `agent_run`, `agent_explore` and the other operations of `agent_manage` aren't covered, because they work with sessions in other tabs and windows on purpose. Source: approved plan.
- Decision: `bind`, `select` and `unbind` of `manage_worktree` may name another window when they have a `session_id`, because an agent can start a session there. Its other operations work on the caller's session or repository, so they follow the rule. Source: approved plan, and review findings for the other operations.
- Decision: a tab that a call names is the route of the call, and only `context_builder` also gets it as an argument. For every client, a tab or window named beside `args` counts like one inside it, and the one inside goes first. A tab ID with spaces around it counts too. The tool's own arguments stay the same for every valid call. If `args` isn't an object, `_rawJSON` and, for `bind_context`, `working_dirs` beside it are taken out of the arguments too. Source: review findings.
- Decision: the check for agents looks at every tab and window that a call names: at the top, and in `args` or under the tool's name at any depth, as an object or as JSON text. It refuses the call if any of them isn't the run's own, whichever one the routing would choose. Null and blank name nothing. Source: request, after review findings.
- Decision: a call that names a tab or window knows the window it runs in, from the record that the dispatcher makes for each call. Source: review finding.
- Decision: a tab ID that isn't valid counts as another tab. An unknown tab or window, or two different tab IDs in one call, get the same refusal, because a retry doesn't help there. A `_windowID` that isn't a number is ignored, so the call runs in the agent's own window. Source: review findings.
- Decision: `agent_manage` and `agent_explore` bind their caller to a session that they create or resume, but never an agent's connection. Source: review finding.
- Decision: the check compares the call's window with the window of the agent's run, and doesn't look at the workspace that the window shows. Switching a window to another workspace ends its agents, so a running agent's window shows its workspace, except for a moment during the switch. Source: orchestrator judgment, after a question from the review.
- Decision: clients that aren't an agent's run can name tabs and windows as before. Source: approved plan.
- Known limit: a Context Builder run that works on a captured context has no tab on record, so its agent can't name even its own tab. The call works without the name.
- Known limit: after an agent starts a child with the `_windowID` of another window, its later `agent_run` calls for that child need the same `_windowID`.
- Evidence: 656 tests pass in the suites that run tools as an agent or name a tab or window, and the product builds. `testAnAgentsToolsRefuseAnotherTab` makes 23 calls that cover every tool in the rule, each with nine ways to name another tab or window. All 207 are refused. It also names the tab in nine other places of a call, such as inside `args` or as JSON text.
- Evidence: the five tests for this change fail without it. One of them also fails without the call's own window, and two fail if the check misses a place where a call can name a tab.
- Evidence: a comparison of 150,000 generated calls found no difference in the tools' own arguments. The chosen tab or window differs in 27,922 of them, as decided: it was named beside `args`, or its tab ID had spaces around it.
- Not checked yet: the debug app.
