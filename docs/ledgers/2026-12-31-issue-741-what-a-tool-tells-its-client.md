# Run ledger: what a tool tells its client

Request: #741, #730, #621 · Plan: `issues-741-730-621-what-a-tool-tells-its-client-2026-12-31.md`

An MCP client or a CLI user got a wrong answer about its own call in three places. Each is one item on its own branch, stacked in this order.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Tell a client with an outdated binding to bind the same tab again (#741) | done | pair · Orchestrate 1/3: say when a client must bind again; engineer · Refactor: #741 bind again | `fix(mcp): ask a client to bind its tab again after a workspace switch` |
| 2. Read a headless operation as the app does (#730) | done | pair · Orchestrate 2/3: read a headless operation as the app does; engineer · Refactor: #730 headless operations | `fix(headless): read a tool's operation as the app does` |
| 3. Refuse the chat flags that `oracle_send` doesn't take (#621) | done | pair · Orchestrate 3/3: refuse chat flags that oracle_send doesn't take | `fix(cli): refuse chat flags that oracle_send doesn't take` |

## 1. Tell a client with an outdated binding to bind the same tab again (#741)

A client binds its connection to a tab with `bind_context`, and the app stores the file access that the tab had at that moment. A switch or reload of workspaces in the tab's window ends that access. Switching back doesn't restore it. Only a new bind does.

- Decision: the client gets an instruction and no automatic repair. While the window shows another workspace, no repair can work, so the instruction is needed anyway. Source: approved plan.
- Decision: one condition, `MCPServerViewModel.outdatedBindingFailure`, decides for every file tool, and `withCurrentBinding` checks it before and after each lookup. The check before a lookup keeps a refused call from waiting for folders or loading an Agent session. The check after it covers a switch while the lookup waits. Source: approved plan for the condition, review findings for the two checks.
- Decision: `apply_edits` and `file_actions` give the same refusal, although the issue names only `manage_selection`. They blamed a worktree and advised the same retry that couldn't work. Source: approved plan.
- Decision: the rule also holds for a tab with an Agent session and for a binding that doesn't store file access, such as one made by the `select_tab` action of `manage_workspaces`. The plan covered only bindings with stored file access whose tab still reads the same folders. The issue has no such limit: a request for one workspace never returns files from another. This made the item larger than planned. Source: review finding, orchestrator judgment.
- Decision: a binding without stored access counts as current only while the window has loaded the folders of the tab's workspace. A call during the loading is refused and doesn't wait. Source: review finding.
- Decision: a call from a run that the app started, such as an Agent Mode or Context Builder run, never gets this refusal, because its agent can't call `bind_context`. Source: approved plan.
- Decision: a tab whose Agent session is still loading is refused in `mutationScopeFailure`, after the outdated binding and before the worktree reasons. Before, `apply_edits` and `file_actions` each checked the loading session first, which would have hidden the outdated binding. Source: review finding.
- Decision: each file lookup finds out once which window and tab its call goes to, so the check for an outdated binding and the lookup work on the same tab. Source: refactor review.
- Rejected: one function that turns both refusals without a retry, for an outdated binding and for a missing worktree folder, into the reply of the edit tools. Only the second one adds that no file was changed, so a shared function needs a special case. Source: refactor review, where the two reviewers disagreed.
- Known and left: if the window switches between a read's lookup and its validation, the client is told once to retry. The next call gets the final refusal. Source: approved plan.
- Known and left: for an outdated binding, `git`, `manage_worktree`, `workspace_context` and `prompt` keep their own refusal texts. `git` says "No VCS repository found in loaded roots."
- Known and left: the reviewers wanted to keep two parts that no test notices when they're switched off: the check before the lookup, and the comparison of the active workspace. The first has no cheap test. The second matters when a workspace is deleted or merged while its window shows it.
- Known and left: five tests in `BindContextFileAuthorityTests` set up a connection with the same lines. One helper would change four older tests that this item doesn't touch.
- Evidence: 524 tests in 21 suites ran without a failure, among them all 44 in `BindContextFileAuthorityTests`. `testAnOutdatedBindingAsksForANewBind` ran five more times and passed. Format and lint are clean.
- Evidence: 14 parts of the change were switched off one at a time, and the four new tests ran for each. With 12 of them off, a test failed for that part's own reason. With the whole rule off, the client got the old texts again. The other two parts are the ones named above.

## 2. Read a headless operation as the app does (#730)

`repoprompt-mcp --backend headless` serves the tools without the app. There, a tool's operation (its `op` or `action` argument) had to be written exactly in lowercase, while the app ignores letter case for every tool but `history`.

- Decision: one step, `MCPDomainStandaloneToolInstaller.operationArguments`, reads the operation before the permission check, the long-running wrapper and the handler, so all three get the same word. The handlers keep their exact comparison. Source: approved plan.
- Decision: a missing operation follows the app's code for each tool, not the issue's list. The issue says that the app requires one for `agent_manage`, but the app lists the sessions. Source: approved plan, confirmed when the build was approved.
- Decision: six tools that answered a call without an operation now refuse it, as the app does and as their definitions say: `app_settings`, `bind_context`, `manage_workspaces`, `manage_worktree`, `oracle_utils` and `history`. Source: approved plan.
- Decision: a handler gets the word that the client sent. The labels that the tool catalog gives to diagnostics, such as `move` for `rename`, never reach one. Source: approved plan.
- Decision: headless refuses what it can't do: every `oracle_utils` operation except `models`, and a `git` diff with `artifacts=true` or `scope=selected`. Source: the issue and the approved plan.
- Decision: `git` checks the operation before it looks for repositories. So in a folder without a repository, `git blame` without a path is now refused too. Before, it returned an empty list. Source: approved plan. The effect on `blame` was found while building.
- Known and left: the handlers keep their own defaults for a missing operation, such as `list_agents` in `agent_manage`. No call reaches them, because the shared step fills in or refuses a missing operation first. One reviewer wanted them gone. Source: approved plan.
- Evidence: 20 tests in `DirectHeadlessCompositionTests` and 104 in `RepoPromptDomainRuntimeTests` ran without a failure. Eight parts of the change were switched off one at a time, and each made a test fail for its own reason. Format and lint are clean, and `repoprompt-mcp` and `RepoPrompt` build.
- Evidence: a server built without this item and the new one got the same calls over stdio. On the old server, `GeT` and `DiFf` were unknown operations, and `oracle_utils` with `sessions` returned the models. The new server read `GeT` and `DiFf` as the app does and refused `oracle_utils` with `sessions`. There, `manage_selection` with `SeT`, `GeT` and `ClEaR` stored, returned and removed a path.
- Evidence: no test shows the order of the step. The two reviewers traced one tool from its registration to its handler, and every reader on the way gets the word that the step returns.

## 3. Refuse the chat flags that `oracle_send` doesn't take (#621)

The CLI commands `chat`, `newchat`, `plan` and `review` all send the MCP tool `oracle_send`. They accepted flags for a chat's name and for diffs, but `oracle_send` has no such arguments, so the app refused every call that used one.

- Decision: the CLI refuses these flags before it sends anything, and names the flag as the user typed it. One function, `MCPCommandParser.oracleSendAlias`, replaces four almost equal copies. Source: approved plan.
- Decision: `--chat-id`, `--model` or `--mode` without a value is an error. Before, the CLI sent the word `true` or an empty value. Source: approved plan.
- Decision: `-c` without an ID continues the tab's chat in `plan` and `review`, and is an error in `chat` and `newchat`. `chat` continues the current chat anyway and `newchat` starts a new one, so in either a bare `-c` can only be a forgotten ID. Source: approved plan.
- Decision: the help names `oracle_send` instead of `ask_oracle`, because only an agent inside the app can use `ask_oracle`. Source: approved plan.
- Decision: the CLI checks the flags before it checks for a missing message. `review --no-diffs "Check this"` reads the message as the flag's value, so with the other order the CLI would only ask for a message. The plan had the other order. Source: review finding, orchestrator judgment.
- Known and left: other unknown flags are still ignored without a message. Checking every flag would change the whole CLI. Source: approved plan.
- Evidence: the new test and the 7 older ones in `CLIModeParsingTests` and `InteractiveREPLSingleShotRoutingTests` ran without a failure. Format and lint are clean, and `repoprompt-mcp` builds.
- Evidence: `repoprompt-mcp --test-parse`, which shows the call that a command would send, ran on 436 command lines, with a CLI built without this item and with the new one. 154 results are the same, 282 changed, and no new result has an argument that `oracle_send` refuses.
- Evidence: six parts of the change were switched off one at a time. Each time, the new test failed on the rows that need that part.
