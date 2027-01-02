# Run ledger: the headless server reads the release app's switches and can bind itself

Request: #859 · Plan: `headless-reads-the-release-apps-switches-2027-01-02.md`

#855 let the headless server (`repoprompt-mcp` without the app) follow the app's approval switches. In release builds that had no effect, because the server read them from another app's preferences. A server that wasn't bound to a workspace yet also refused its first bind.

**Switches that are already on in the installed app start to count with this build.** With "Auto-approve All Operations" or an operation's own switch on, a release headless server creates and deletes workspaces and adds and removes folders without a typed grant. #855 meant it to, but in release builds it never did.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The headless server reads the release app's switches and can bind itself | done | pair · Orchestrate 1/1: headless reads the release app's switches (#859); engineer · Refactor: headless switches in release (#859) | `fix(mcp): name the release app that packaging builds`, `fix(mcp): let an unbound headless server choose its workspace` |

## 1. The headless server reads the release app's switches and can bind itself

- Decision: one work item for both faults. They serve the same issue and share no file, and together they're small. Source: orchestrator judgment.
- Decision: `version.env` stays the source of the app's identifier, and a test compares the code with it. Generating Swift from it would add a build step for one string. The old identifier belongs to upstream's planned successor app, which this distribution doesn't build. The launch of the app with `open -b` reads the same value, so it's right now too. Source: #859, approved plan.
- Decision: a fresh server's first bind was affected, so it's fixed here. The policy refused an unbound connection before it looked at the switches or at the operations that need no grant. The same happened after a server deleted its own workspace. Source: independent review of #855, approved plan.
- Decision: the routing of a call has three states instead of two: resolved, unbound and unresolved. Only a live registration without a binding is unbound. Every other failed lookup stays refused. Source: approved plan.
- Decision: while unbound, the client that started the server may use `bind_context` and `manage_workspaces` under the same switches and permissions as a bound one. It could reach all of that with one bind, so a shorter list would protect nothing. Every other tool stays refused, and so does creating a worktree. Child agents and the app get no exception. Source: approved plan.
- Decision: stored grants don't count while unbound, because a grant for one workspace would then cover every other. Source: approved plan.
- Decision: a refusal on an unbound server says to bind a workspace first and names the switch, if there is one. Reads that need a workspace give the same sentence, where they showed the internal name `unboundConnection`. Source: approved plan.
- Decision: a workspace change that names no workspace can meet a bind that a parallel call makes at the same moment, and then acts on that workspace. The result is the same as making the two calls one after the other. Source: approved plan; one reviewer asked for more.
- Decision: the message names the switch also when a call names no workspace, where the switch alone wouldn't help. Its first sentence already says to bind one. Source: orchestrator judgment.
- Evidence: 171 tests in the eight affected suites passed with no failure. Ten deliberate faults in the sources each made a new or extended test fail, among them the old identifier, the old order of the checks, and a failed lookup taken for unbound. `make dev-lint` and `make guardrails` passed, and both programs built.
- Evidence: with the debug build and a temporary profile folder, a fresh server refused its first bind before the change and made it after. Edits, `create` and the creation of a worktree stayed refused while unbound.
- Evidence: the implementing agent's review had two rounds and ended without findings from both reviewers. The refactor review had two rounds. The last one found no change in behavior and one misplaced comment, which is corrected.
- Evidence: the installed app's `Info.plist` has the identifier that the code now names.
- Limit: a release server that reads the release app's switches live isn't proven, because no release server is started on the production profile for a test. A release server under a temporary home folder wasn't tried either, because macOS may still give it the real user's preferences.
- Limit: the switches in a running app still need the debug app.
- Limit: a server whose bound workspace can't be found stays refused until it restarts, as before. That happens when the workspace's folder is gone, when the app deletes the workspace, or when the server starts on a tab that belongs to a worktree.
- Deferred: three optional test cleanups from the refactor review, and a shorter form of the app's own routing lookup. None changes what the code does.
