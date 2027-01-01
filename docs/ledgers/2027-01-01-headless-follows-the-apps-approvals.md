# Run ledger: the headless server follows the app's approval switches

Request: none · Plan: `oracle-context-builder-full-agents-2027-01-01.md`, item 11

The headless server (`repoprompt-mcp` without the app) asked for a typed grant before nearly every change, also for changes the app never asks about or the user had already approved in the app's settings. It now follows the app.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. The headless server follows the app's approval switches | done | pair · Orchestrate 1/1: headless follows the app's approval switches; engineer · Refactor: headless approvals | `feat(mcp): let the headless server follow the app's approval switches` |

## 1. The headless server follows the app's approval switches

- Decision: creating or deleting a workspace and adding or removing a folder need no grant while the app's switch for that operation, or "Auto-approve All Operations", is on. The switch decides without the folder check, because creating a workspace and adding a folder bring in a new folder. Source: approved plan.
- Decision: the client that started the server needs no grant for what the app doesn't ask an outside client about, such as edits, file actions, exports and binding a workspace. File changes stay inside the bound workspace's folders. Source: approved plan.
- Decision: creating a worktree keeps the grant, also while everything is approved, because it changes the repository's branches and makes a new folder, like creating a workspace and adding a folder. This replaces the plan's rule for it. Source: user.
- Decision: trusted clients don't count, because a headless client only claims its name. A server with its own profile folder follows no switches, because it belongs to no app. Child agents keep their own rule. Source: approved plan for trusted clients, orchestrator judgment for the other two.
- Decision: the saved settings type moved from the app to `RepoPromptShared`, and both programs decode the same type. The first version decoded the settings a second time and had to fail in the same places as the app. Source: refactor review.
- Decision: the domain runtime only asks whether the app approves a workspace action, and gets yes or no. The layout check doesn't let its test target depend on `RepoPromptShared`, so the switches and their names stay in the headless server. Source: layout check, orchestrator judgment.
- Decision: a refusal is a fixed sentence with the app's switch, the `policy grant` command, the client's fingerprint and which folders need a `--root`. It doesn't repeat folders, because the client chooses them and a person would paste the command. Source: refactor review; the reviewers first disagreed.
- Decision: the headless server shows every policy refusal as its message. Before, a client saw only an internal name such as `grantMissing`. Other errors still show their internal name. Source: orchestrator judgment.
- Evidence: 68 tests in the seven affected suites and filters passed with no failure, 25 of them in `DirectHeadlessCompositionTests` and 15 in `DomainProtectedMutationSecurityTests`. With five deliberate faults in the sources, each of the five new tests failed. `make dev-lint` and `make guardrails` passed, and both programs built.
- Evidence: the refactor review, which read the final code, ended without findings from both reviewers. Nothing ran live: the switches in a running app and the creation of a worktree with a grant still need the debug app.
- Evidence: no automated test reads the app's real preferences, because a test would have to write to the user's preferences folder. The debug app has to show that a switch flipped while the server runs counts from the next call.
