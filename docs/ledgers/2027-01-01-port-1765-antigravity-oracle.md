# Run ledger: Antigravity as an Oracle (port of upstream PR 1765)

Request: none · Plan: `antigravity-provider-2027-01-01.md`

Let the app ask Google Antigravity's models through the installed `agy` program, as the primary or an additional Oracle. An Oracle is one question to a model with a packed context. This run covers the plan's item 1 only.

Base: `main` at `bac1fc876`.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Launch trust, ACP provider and answer collector | done | pair · Orchestrate 1/4: trust, ACP contract, read-only rule; engineer · Refactor: agy part 1 | `fix(process): trust programs in Homebrew's install folders`, `feat(ai): run a question through the Antigravity CLI` |
| 2. Project folders and oversized messages | pending | | |
| 3. Oracle provider, models, settings and documents | pending | | |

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
- Not shown: nobody has run the real `agy` with this code. How its answer text arrives after a tool call wasn't recorded either.
