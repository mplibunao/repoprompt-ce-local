# Run ledger: open the card of a finished `ask_oracle` call

Request: #614 · Plan: none

When several Oracles, a group, answered an `ask_oracle` call, its card had no link to their chats until the app was relaunched. The run finds the cause and fixes it where the card gets its chat ID.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. The card opens before a relaunch | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(agent-mode): open the card of a group's ask_oracle call` |

## 1. The card opens before a relaunch

- Finding: `AgentOracleAuthoritativeChatIDPolicy` refused every reply with a second `chat_id`. A reply from several Oracles has one for each of them in `oracle_results`. The saved summary has only the first ID, so the card worked after a relaunch. With one Oracle, the card already had its link in Claude Code.
- Decision: the rule skips the reply's own `oracle_results`, because the ID beside that list opens the whole group. Any other nested ID still counts as a conflict. Source: orchestrator judgment.
- Decision: the fix is in the rule and not in the card, because the card of a running call uses the same rule. Source: orchestrator judgment.
- Evidence: with the old rule, the new test fails for the live card of a group's reply, with and without exported answers. The live card of one Oracle's reply and every restored card pass. With the change, all 142 tests pass in the 13 suites closest to it. Lint, guardrails and the `RepoPrompt` build pass.
- Deferred: the cards of Cursor and Grok Build. The app sends agents only formatted text, and by the code the update that such an agent sends back replaces the full reply on the card. That update probably has the chat ID only inside the text, where the rule doesn't look, so the card would have no link, before and after a relaunch. If the update holds the reply's fields instead, the app's copy has its ID twice, and the card has no link until a relaunch. No recorded update shows which of the two happens. It has no issue yet. Source: review and refactor findings.
- Deferred: the live check in the debug app.
