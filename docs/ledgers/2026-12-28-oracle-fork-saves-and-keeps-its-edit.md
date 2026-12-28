# Run ledger: save each Oracle fork and keep a pending edit

Request: the review of [#644](2026-12-28-issue-644-fork-the-shown-chat.md), without an issue · Plan: none

A fork of an Oracle chat is on disk as soon as it's made, and an edited message stays in its editor until it's sent.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Forks and edits | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass; two more reviews by agents on other model families | `fix(oracle): save each fork and keep a pending edit` |

## 1. Forks and edits

- Decision: `forkChatSession` saves the new chat by its own ID before the switch and returns the ID. The save after the switch stays for a fork that became the active chat, because it then takes over the window's files and prompts. Source: request, and orchestrator judgment for the second save.
- Decision: a submitted edit stays open until it's sent or canceled. While it's being sent, the editor, its buttons and the edit button are disabled. Source: review findings.
- Decision: deleting a chat while another one is opening also clears the ID of the chat that was opening. Otherwise, edits would stay pending until the next switch. Source: review finding.
- Decision: the fork of a pending edit stays in the list. Deleting it would be a new kind of automatic cleanup for a rare case. Source: orchestrator judgment.
- Decision: quitting doesn't wait for the save of a fork, as for every chat save today. An answer that is running at a quit is #551. Source: request.
- Evidence: the six affected suites pass, 166 tests. Without the change, the three new tests fail. `RepoPrompt` builds, and lint and guardrails pass.
- Deferred: the live check in the debug app.
