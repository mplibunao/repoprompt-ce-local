# Run ledger: what a tool tells its client

Request: #741, #730, #621 · Plan: `issues-741-730-621-what-a-tool-tells-its-client-2026-12-31.md`

An MCP client or a CLI user got a wrong answer about its own call in three places. Each is one item on its own branch, stacked in this order.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Tell a client with an outdated binding to bind the same tab again (#741) | done | pair · Orchestrate 1/3: say when a client must bind again; engineer · Refactor: #741 bind again | `fix(mcp): ask a client to bind its tab again after a workspace switch` |
| 2. Read a headless operation as the app does (#730) | pending | | |
| 3. Refuse the chat flags that `oracle_send` doesn't take (#621) | pending | | |

## 1. Tell a client with an outdated binding to bind the same tab again (#741)

A client binds its connection to a tab with `bind_context`, and the app stores the file access that the tab had at that moment. A switch or reload of workspaces in the tab's window ends that access permanently.

- Decision: the client gets an instruction and no automatic repair. While the window shows another workspace, no repair can work, so the instruction is needed anyway. Source: approved plan.
- Decision: one condition, `MCPServerViewModel.outdatedBindingFailure`, decides for every file tool, and `withCurrentBinding` checks it before and after each lookup. The check before a lookup keeps a refused call from waiting for folders or loading an Agent session. The check after it covers a switch while the lookup waits. Source: approved plan for the condition, review findings for the two checks.
- Decision: `apply_edits` and `file_actions` give the same refusal, although the issue names only the selection. They blamed a worktree and advised the same retry that couldn't work. Source: approved plan.
- Decision: the rule also holds for a tab with an Agent session and for a binding that doesn't store file access, such as one made by `select_tab`. The plan covered only stored access while the tab reads the same checkout. The issue has no such limit: "A request for A never returns files from B." This made the item larger than planned. Source: review finding, orchestrator judgment.
- Decision: a binding without stored access counts as current only while the window has loaded the folders of the tab's workspace. A call during the loading is refused and doesn't wait. Source: review finding.
- Decision: a run in Agent Mode never gets this refusal, because its agent can't call `bind_context`. Source: approved plan.
- Decision: a tab whose Agent session is still loading is refused in `mutationScopeFailure`, after the outdated binding and before the worktree reasons. Two callers checked it before the lookup, which hid the outdated binding. Source: review finding.
- Decision: each file lookup resolves its call's route once and passes it on. Before, the check for an outdated binding and the lookup resolved it separately. Source: refactor review.
- Rejected: one conversion for the two final refusals of the edit tools. Only one of them says that no file was changed, so a shared one needs a special case. Source: refactor review, where the two reviewers disagreed.
- Known and left: if the window switches between a read's lookup and its validation, the client is told once to retry. The next call gets the final refusal. Source: approved plan.
- Known and left: `git`, `manage_worktree`, `workspace_context` and `prompt` keep their own refusal texts. `git` says "No VCS repository found in loaded roots."
- Known and left: the reviewers wanted to keep two parts that no test notices when they're switched off: the check before the lookup, and the comparison of the active workspace. The first has no cheap test. The second matters when a workspace is deleted or merged while its window shows it.
- Known and left: five tests in `BindContextFileAuthorityTests` set up a connection with the same lines. One helper would change four older tests that this item doesn't touch.
- Evidence: 524 tests in 21 suites ran without a failure, among them all 44 in `BindContextFileAuthorityTests`. `testAnOutdatedBindingAsksForANewBind` ran five more times and passed. Format and lint are clean.
- Evidence: 14 parts of the change were switched off one at a time, and the four new tests ran for each. With 12 of them off, a test failed for that part's own reason. With the whole rule off, the client got the old texts again. The other two parts are the ones named above.
