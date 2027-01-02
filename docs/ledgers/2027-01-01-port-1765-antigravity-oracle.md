# Run ledger: Antigravity as an Oracle (port of upstream PR 1765)

Request: none · Plan: `antigravity-provider-2027-01-01.md`

Let the app ask Google Antigravity's models through the installed `agy` program, as the primary or an additional Oracle. An Oracle is one question to a model with a packed context. This run covers the plan's item 1 only.

Base: `main` at `05e4d40f2`. The items were built on `bac1fc876` and `0f6b8bde3`, and rebased without a conflict.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Launch trust, ACP provider and answer collector | done | pair · Orchestrate 1/4: trust, ACP contract, read-only rule; engineer · Refactor: agy part 1 | `fix(process): trust programs in Homebrew's install folders`, `feat(ai): run a question through the Antigravity CLI` |
| 2. Project folders and oversized messages | done | pair · Orchestrate 2/3: project folders and oversized messages; engineer · Refactor: agy part 2 | `feat(ai): tell an Oracle where the project is` |
| 3. Oracle provider, models, settings and documents | done | pair · Orchestrate 3/3: Oracle provider, models, settings, documents; engineer · Refactor: agy part 3 | `feat(ai): ask Antigravity's models as an Oracle` |
| 4. Follow-up after the live checks | done | engineer · Orchestrate 1/1: follow-up after the debug-app round | `fix(chat): drop the blank lines a chat name leaves behind`, `fix(oracle): report a stopped Oracle in plain words`, `feat(ai): say what else an Antigravity Oracle can reach`, `fix(ai): end hung Antigravity runs and keep a disconnect` |

## Before item 1: what `agy` 1.6.4 does

Recorded from `agy acp` in a throwaway repository, outside the app. Two short questions to Gemini Hydrogen (Low) used 22,339 and 29,480 input tokens, 263 and 460 output tokens, and read 17,220 and 73,823 tokens from the cache.

- It starts in the mode `default`, which asks before commands, edits and reads outside the project.
- A command starts in the session's folder. The request names the command and no folder.
- A command that is allowed once runs, and the turn goes on. A refused request ends the turn without an answer, and the session stays open.
- A tool call reports `in_progress` before its permission request, so only `completed` shows that it ran.

## Decisions for the whole run

- Decision: the Oracle works as a full agent in the project's folder, with `agy`'s own prompt and tools. The app adds no sandbox and no limits of its own, and the prompt says what a call is for. Upstream's Oracle starts in an empty folder, tells the model not to use tools, and cancels the run at the first permission request. Google's terms permit running the unmodified agent through its supported interfaces and prohibit using it as a bare inference service, and a text-only Oracle is closer to the second. Source: user, January 1.
- Decision: a read-only rule for `agy`'s requests was planned, built and removed before any commit, because of the decision above. Source: user, January 1.
- Decision: permissions follow T3 Code. `agy` stays in its mode `default`, and the app allows each request once. Upstream's Agent Mode passes `--dangerously-skip-permissions` at Full Access, and this port doesn't. T3 Code is the reference for staying within Google's terms, allowing a request once is shown to work in the recording above, and it changes nothing in the user's `agy` settings. Source: user for the reference, orchestrator judgment for its use here.
- Decision: what an Oracle may do is a level, decided per Oracle in one function: packed context only, or full agent. Antigravity has only the second, every other provider has the first today. A setting per Oracle comes later. Source: user.
- Decision: the last message of the run is the answer. There is no tool for handing in an answer. A turn that ends without one is reported as incomplete with the text so far. Source: user for the first two, approved plan for the third.
- Decision: the texts that reach a model are the project note and the two notes for a message over the size limit. The user approved the exact wording of each, and of the project note in its version for a full agent. Source: user.
- Decision: to try a change, the Oracle makes a copy of its own, in a temporary folder or a Git worktree, and removes it afterwards. The project note says so, and the app creates no worktree for it. Source: user.
- Decision: the settings help and the documentation advise against using this Oracle on a branch you don't trust. It runs commands there, and `agy` runs the hooks that a project defines. Source: user.
- Decision: reading Antigravity's usage or quota, polling for models, and upstream's managed copy of the program are not ported. Source: user for usage, approved plan for the rest.
- Decision: `agy`'s `--sandbox` option isn't passed. Every command failed under it on the development Mac, because the sandbox refused to start the shell. Source: orchestrator judgment, from the recording.

## 1. Launch trust, ACP provider and answer collector

ACP, the Agent Client Protocol, is JSON-RPC over a child process's pipes. `agy acp` speaks it, and the app's bridge runs one question through it.

- Decision: a program in Homebrew's `Cellar` or `Caskroom` may start although the `admin` group can write to those folders, as long as nobody else can and no folder has an extended access list. Members of that group can become root anyway. Upstream also allows `/Applications`, which nothing here needs. The rule applies to every agent program. Source: approved plan.
- Decision: an ACP run no longer needs an Agent Mode agent. `ACPRunRequest.agentKind` is optional, and the Agent Mode runner refuses a request without one. A new agent kind would have touched about 30 files for a provider that only answers questions. Source: approved plan.
- Decision: a question goes out only after `agy` has confirmed the mode `default` and the model with its thinking level. The model is always sent, because `agy` can report one as current that it hasn't loaded. Upstream falls back to the base model when the reported pair isn't listed. Here the question fails, because it could otherwise run at another level. Source: approved plan, and the review for the last point.
- Decision: the app never keeps `agy`'s messages or quotes them in an error of its own, because the first answer names the account's plan. Raw lines that `agy` logs to stderr are discarded too. An error that `agy` returns is shown, because its text is meant for the user. Source: refactor review for the first, approved plan for the second.
- Decision: the child process gets two Git variables. `GIT_OPTIONAL_LOCKS=0` keeps an Oracle's `git status` from taking the lock that another agent's commit needs, and `GIT_NO_LAZY_FETCH=1` keeps it from fetching in a partial clone. Source: approved plan.
- Decision: the guard that keeps tests from starting installed agent programs covers `agy`. Source: orchestrator judgment, on the agent's proposal.
- Evidence: 25 suites with 309 tests passed, and the app, format, lint and guardrails had no findings. Seven of the tests run questions against a fake `agy` built from the recording. With each of these switched off, a test fails: confirming mode and model, sending the model that is already current, approving a request, and approving it only once.
- Review: the correctness review ended with nits from one reviewer. The other asked for five more changes, of which two are fixed, one moved to item 3, and two were declined. The refactor review led to nine changes, and its follow-up ended with nits and one declined request, to hide the text of errors that `agy` returns.
- Not changed, older than this run: a malformed permission request gets no answer, stopping while the program is still being located doesn't stop its launch, and the error for a request without a one-time approval speaks of "headless discovery".
- Not shown by the tests: the real `agy` with this code. Item 4 has the live checks.

## 2. Project folders and oversized messages

- Decision: a packed question names the project's folders and the selected files, whichever Oracle answers. In a tab with a worktree these are the worktree's folders. Without a tab context they are the workspace's visible folders, because the scope that packing uses then also holds other sessions' worktrees. The app's Git data folder is never one of them. Source: approved plan, and the refactor review for the last point.
- Decision: the working folder is the one that holds the most selected files. Source: approved plan.
- Decision: a message may hold 180,000 UTF-8 bytes. An older version of `agy` dropped everything after 192,000 without an error, and nobody has recorded whether 1.6.4 still does. Over the limit, the contents of the selected files are replaced by their paths and line ranges. If that isn't enough, the file map and the diff go into a private folder, which only the user can open and which is removed when the process has ended. A message that is still too long is refused with its size. Source: approved plan.
- Decision: in such a message every selected file is listed by its path, also one outside the project's folders. The plan kept those in the message because the agent couldn't have read them, and that reason went away with full access. Source: orchestrator judgment.
- Decision: both places that pack a question now share one function, which goes through the files once. What other providers receive stays the same. Source: refactor review.
- Evidence: 21 suites with 395 tests passed, and the app, format, lint and guardrails had no findings. A comparison of the packing code before and after this item gave the same bytes in 21,660 cases. With each of these switched off, a test fails: the worktree's folder, the visible folders without a tab context, the exclusion of Git data, and counting bytes instead of characters.
- Review: the correctness review took three rounds and ended with one rejected finding, the repeated list below, and a minor one. The refactor review led to five changes. Its follow-up ended with nits and one declined point: a lookup context that covers everything loaded would bring in other sessions' worktrees, but no caller passes one.
- Not changed: a saved section order that names a section twice repeats the list of paths, as it repeats the section for every provider. The folders are read just after the files are packed, so a workspace that changes in that moment could give another folder. The message names the folder.
- Not shown by the tests: whether `agy` can read the private folder. It can, as item 4 says.

## 3. Oracle provider, models, settings and documents

- Decision: Antigravity is an Oracle only. It has a provider type and a model case of its own, and no Agent Mode agent. Its models can be the primary or an additional Oracle, and the model in Built-in Chat. Source: approved plan.
- Decision: each question starts its own `agy` process, which ends with the answer. Canceling one question leaves the others running. Source: approved plan.
- Decision: the app reads the list of models only when the user presses Connect or Refresh models, and from the session that a question opens anyway. Nothing runs on a timer or at launch. Source: approved plan.
- Decision: only the user picks an Antigravity model. No automatic choice and no fallback takes one, because this Oracle runs commands in the project and uses the user's own account. Source: refactor review.
- Decision: after a launch, the saved list is loaded before the models are shown. Connecting, refreshing and disconnecting in one window update the others. Source: refactor review.
- Decision: questions run through the class that already runs the model checks of Cursor, OpenCode and Grok Build, and it is renamed from `ACPModelCheckRunner` to `ACPTaskRunner`. At quit, those checks still get two seconds. An Oracle's shutdown waits until every process has ended. Source: refactor review.
- Decision: a progress note from `agy` is shown at once, because its answer arrives whole at the end. Source: refactor review.
- Decision: the reasons for the full agent and for approving each request once are in the architecture decision record [`2027-01-02-antigravity-oracle-works-as-a-full-agent.md`](../adr/2027-01-02-antigravity-oracle-works-as-a-full-agent.md).
- Evidence: 47 suites with 727 tests passed on `05e4d40f2`. They include the suites of items 1 and 2. The app, format, lint and guardrails had no findings. With each of these switched off, exactly its own test fails: loading the saved list, telling other windows, leaving Antigravity out of the automatic choice, canceling every task before waiting for the first, showing a progress note at once, letting a disconnect in another window end a running connect, and removing the project access for an Oracle that only gets the packed context. An earlier run showed the same for canceling one question only.
- Review: the correctness review took one round and a follow-up, and two of its findings are fixed. The refactor review led to nine changes. Its follow-up found that a connect which is still running could undo a disconnect in another window. That and three small points are fixed as the reviewers proposed, and a test covers the disconnect. There was no third round.
- Not changed: the account name without a stored key, the two lists of agent programs in the code, and the startup of a discovery session repeat what the other agent programs do. A private folder can be removed while a process that is already being stopped still ends. A refresh that ends after a disconnect still saves its list.
- Not shown by the tests: the real `agy`, and the settings card on screen. Item 4 has the live checks.

## 4. Follow-up after the live checks

The debug app ran the first three items with the real `agy` 1.6.4, and six checks passed. Connecting listed 23 models, and they were still there after a relaunch. The Oracle read the worktree's files and a second project folder, ran commands and a small test without leaving a file behind, and read a message over the limit through the private folder. It answered beside a Codex Oracle, and stopping it ended only its own process within a second. The checks also found four small faults and one fact that the texts left out.

- Decision: the project note tells the Oracle that its tools may reach beyond the project, and to use them only as far as the question needs. `agy` loads the MCP servers of the user's own configuration by itself, and the app approves their requests like all others. Source: coordinator, who settles the Oracle's own prompt text under the owner's standing decision.
- Decision: the settings card and the documentation name those servers too. Source: coordinator.
- Decision: the app doesn't limit those servers or ask about them. That follows from the decision above that the Oracle is a full agent without limits by the app. Source: user, January 1.
- Decision: an answer that starts with a chat name tag now starts at its first line. The app cut the tag out and left the blank lines behind it. This was older than the port and affected every Oracle, so the fix is in the shared extractor and in a commit of its own. Source: live checks.
- Decision: an Oracle that is stopped alone reports "Oracle lane was cancelled." instead of Swift's raw error, in a question to several Oracles and in Context Builder's follow-up answer. This was older than the port too, and has a commit of its own. Source: live checks, and the review for Context Builder.
- Decision: the subtitle on a provider's settings card shows code as code. That also corrects the cards of Claude Code and Grok Build. Source: live checks.
- Decision: `app_settings` lists Antigravity's models only while it is connected, as the model picker does. Disconnecting keeps the saved list. Source: live checks.
- Evidence: 52 suites with 756 tests passed on `05e4d40f2`, including the suites of items 1 to 3. The app, format, lint and guardrails had no findings. With each of these switched off, exactly its own test fails: the cut behind the chat name tag, the text of a stopped Oracle in both places, and the connection check in `app_settings`.
- Review: the correctness review found no fault in the app's code and ended with one small change to a test. The refactor review found nothing to restructure. Both asked for a test to keep the saved models that it clears. That was declined, because every test process has a home folder of its own.
- Deferred: `app_settings` still lists the models of other providers that aren't connected. The partial answer of a stopped or failed Oracle can still hold the chat name tag.
- Not changed: a link in an answer to a file in the private folder is dead once the answer has arrived, because the folder is removed.

### Second review round

A reviewer with another model read the whole change in the pull request and reported five findings. All five held in the code, and all five are fixed.

- Quitting during Connect or Refresh models left the `agy` process and its temporary folder behind. The quit now ends both, within the same two seconds that the model checks of the other agents get.
- A question to which `agy` never answers had no end in Built-in Chat and `oracle_send`. Decision: a question ends after 100 minutes without any message from `agy`, and a working agent has no other limit. `agy` sends nothing while a command runs, as the recording shows, so a long build is silent too. 100 minutes is also what Claude Code's Oracle gets for a whole answer. Time in which the Mac sleeps doesn't count. The limit is an option of the shared ACP controller, which sees every message, and no other agent uses it. Source: coordinator for the rule, orchestrator judgment for the period and the place.
- A Disconnect in one window could be undone by a Connect that was still running in another. One counter for all windows now decides that, so it also holds for a window that was closed in the meantime. A window runs one Connect at a time. Source: the finding, and the refactor review for the closed window.
- After a relaunch, `app_settings` listed no Antigravity models until a window had loaded the saved lists. It now loads them itself. That brings back the saved models of Cursor, OpenCode and Grok Build a moment earlier too.
- The mode `default` was checked in one step and the question sent in the next. Both now happen in one step. No test covers the moment between them, because it can't be staged reliably. The existing test for a mode that isn't confirmed covers the check.
- Evidence: 52 suites with 760 tests passed on `05e4d40f2`. The app, format, lint and guardrails had no findings. With each of these switched off, exactly its own test fails: ending the model check at quit, the limit for silence, ending the process before the question, counting messages that bring no result, the shared counter for a closed window, telling the other windows in the same step, and loading the saved lists. Nobody has tried these fixes in the debug app yet.
- Review: the correctness review took two rounds. It led to the process ending before the question does, and it ended with one declined point: a reply that arrives just after the 100 minutes can replace the plain sentence with a protocol error. The refactor review left the shared ACP code as it is, and asked for the shared counter's rules and for the quit's own limit in the test.
- Not changed, older than this run: Context Builder ends a follow-up answer after 10 minutes without activity, so a silent command that runs longer there is cut off.
