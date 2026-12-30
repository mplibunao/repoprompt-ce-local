# Run ledger: a Claude effort belongs to the chat

Request: #689 · Plan: a one-page local working file · Builds on [#453](2026-12-30-issue-453-save-the-picked-model.md)

An effort picked in one Claude chat changed every other chat on the same model. This run gives each chat its own effort, as it has its own model.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| A Claude effort belongs to the chat (#689) | done | none, written by the builder | `fix(agent-mode): keep a Claude effort with its chat` |

## Decisions

- Decision: the effort is part of the chat's model ID, as `claude-sonnet-5-6:low`. Handoffs and `agent_run` already store it that way, and the launch, a running process, the file and the model menu already read it. A separate field, as Codex has it, would need new code in all of them, and build 89 wouldn't read it. Source: approved plan.
- Decision: the last effort picked for a model stays a preference. It's the start value for a new chat, for a model that's new to a chat, and for an agent's call that names a model without an effort. A model without a pick of its own starts at the last effort picked for any Claude model, as before. The model a chat already has keeps its effort. Source: #689 and approved plan.
- Decision: a chat saved without an effort takes the last pick when it loads, without being marked as changed, and keeps it from its next save on. The plan first proposed a one-time copy of the old values. It was dropped, because it would only have frozen old chats at the value of one day, and it would have left a second preference and a migration in the app for good. Source: coordinator.
- Decision: the composer shows the effort in the chat's ID, if the model supports it. Before, it always showed the preference. Source: approved plan.
- Decision: if a model no longer supports a saved effort, only the effort goes. The check used to refuse the whole ID, and the default model took its place. With an effort in every ID, that would have become more common, for example after a change of a custom backend's models. Source: builder's judgment.
- Decision: "Default" as a model gets no effort by itself. The Claude menu doesn't offer it, and only old chats and an agent's call can have it. An effort picked there stays in that chat, also when an agent names Default again. A new chat takes the model without it, and a handoff starts at Default and not at the first model in the list. Only Claude's own Default is looked up that way, so another provider's model isn't read as a Claude ID. Source: approved plan for the first part, review for the rest.
- Decision: the handoff looks for the chat's exact model ID first, and only then for the same model without the effort. #419 does that for a model whose effort Claude Code no longer lists, and this change adds Claude's own Default. If the list ever has Default with the chat's effort, the handoff starts with that row and not with the one without an effort. Source: coordinator, for a note from the review.
- Decision: a Compose tab stays open after its first send. Its next chat then takes the last effort picked, unless one was picked in the tab since. After a refused send, the tab keeps its effort. Source: review.
- Decision: a click on the effort that is already shown saves the chat if its file lacks that effort, also if the file names no model at all. Only a chat from before this change can be in that state. Opening a chat still saves nothing. Source: review.
- Decision: the Codex part of #689, a chat that loses its effort when an agent resumes it, is fixed in #453, because the review found that a pick saved there made it worse. Source: coordinator.
- Evidence: build 89 can read these chats. A test on its commit, `e32f0cf7b`, opened chat files with `claude-sonnet-5-6:low`, `claude-sonnet-5-6:xhigh`, `opus:max` and `claude-opus-9-9:medium` while the last pick was High. Each chat had its model, the settings for Claude Code had its effort, and the next save wrote the same ID. Only the menu showed High. The test isn't committed.
- Evidence: 1,394 tests in 73 suites pass on the code before the last two small fixes, a file that names no model and the handoff of other providers. On the final code, 134 tests pass in the four suites that these two touch, as do lint and the `RepoPrompt` build. Eighteen runs, each without one part of the change, each fail in the matching test: nine on the code before the review, seven for the parts that the review added, and two for the last fixes. With the old way of storing it, a pick goes to the other running chat too, and the saved chat has no effort. Without the review's parts, a Compose tab's second chat starts at the first one's effort, a click on the shown effort isn't in the file, Default loses its effort when an agent names it again, a new chat copies it, and a handoff from Default starts with Opus.
- Limit: a Compose tab that has never sent anything keeps the effort it had when it was opened, also after another one is picked in a chat. The tab shows that effort.
- Not covered by a test: the effort that a new chat gets if the app moves it to Claude after another provider disconnects, and the effort shown while a chat is still loading.
- Review: DeepSeek found two failing tests, which were wrong assumptions in the tests, and two notes on Default, which are covered above. Astra found the Compose tab, the click and Default, which are the decisions above, and a kept process on a GLM, Kimi or custom backend that can stay at its old effort. That one is the same in build 89, so it's a limit in the pull request and gets its own issue.
- Deferred: `agent_manage` ignores a separate `reasoning_effort` for a Claude chat without an error. It gets its own issue.
- Deferred: the live check in the debug app.
