# Run ledger: start an agent from a tab with a worktree

Request: issue #486 · Plan: none, the plan was agreed in messages

An `agent_run` start that can't use its tab's worktree is refused with the reason and with the arguments that do start an agent.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Refusals that say what to do | done | none, written by the orchestrator; four agents that didn't write it, two for reviews, one for the refactor pass, and one for the wording | `fix(mcp): say how to start an agent when the tab's worktree is gone` |

## 1. Refusals that say what to do

- Decision: a start from a tab whose worktree folder is missing is refused and isn't retryable. It names the tab and the worktree with the text the file tools use, and then `inherit_worktree=false`, `worktree`, or another tab. It doesn't start in the workspace's own checkout by itself, because the agent could edit files there before the caller reads where it runs. Source: approved plan; the ledger of [#332](2026-11-03-issue-332-stale-worktree-error.md) has the same rule for the file tools.
- Decision: every other reason for which the app can't read the tab is an internal error that starts with `Retryable launch_source_unavailable`, gives the reason, and asks for a retry. This includes a tab that changes or closes while the app reads it. Source: approved plan, the issue's acceptance criteria, and review findings.
- Decision: the answer for a missing worktree also covers a tab that has its own worktree and no agent session yet: a refusal that isn't retryable. The text gives `worktree=@id:<id>` for that worktree. Source: approved plan.
- Decision: for a worktree of a root that isn't the workspace's first one, the text names only `inherit_worktree=false`. A start binds only the first root, and in the debug app, a session created from such a tab couldn't be bound with `manage_worktree` `op=bind`. Source: live check; request.
- Decision: the texts don't show an absolute path. Source: ledger of [#332](2026-11-03-issue-332-stale-worktree-error.md).
- Decision: the check runs before the new session's tab is created, so a refusal doesn't leave a tab behind. Source: orchestrator judgment.
- Decision: when the app can't read the tab, it checks whether the worktree folder still exists. A folder that was deleted during the read is then reported as missing too, because a retry can't succeed. Source: review finding; orchestrator judgment.
- Decision: paths inside tab names aren't removed. Source: ledger of [#332](2026-11-03-issue-332-stale-worktree-error.md).
- Decision: no text names `worktree` unless the workspace's first root is the top folder of a Git repository, because a start can refuse the worktree if only a subfolder is loaded. Source: review findings.
- Evidence: the six tests of the new suite `AgentRunStartFromTabWorktreeTests` and the 228 tests of the seven suites closest to the change pass. All six fail without the change. They send starts through the window's own tool service, and only the hand-off to a provider is replaced. Two of them check that the arguments a refusal gives do start an agent in the folder they promise. In a debug build, agents reported their folder with `pwd`: after the worktree was deleted, a plain start was refused, `inherit_worktree=false` ran in the main checkout, and `worktree` ran in the other worktree. For a tab with its own worktree, the value in the text ran there. Lint and guardrails pass. The `RepoPrompt` build and the debug build ran before the text for other roots was shortened.
- Deferred: several starts sent at the same moment, before the app has loaded their worktree, still displace each other, and all but one are asked to retry. Sharing one load is #695.
