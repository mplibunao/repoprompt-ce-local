# Run ledger: the app keeps the model I chose for a chat

Request: #422 and #477 · Plan: `p5-models.md`, a local working file

The app replaced a chat's provider or model by itself in three cases: a chat loaded while its provider wasn't connected, a saved model that the provider's list didn't have, and an unsent handoff whose provider disconnected. This run makes the chat keep its choice and lets the send say why it can't run.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Loading a chat keeps its model (#422) | done | none, written by the builder | `fix(agent-mode): keep a chat's model while its provider is away` |
| 2. A disconnect moves only an untouched new chat (#477) | done | none, written by the builder | the same commit |

## 1. Loading a chat keeps its model

- Decision: loading takes the model from the file and doesn't look at which providers are connected. The second check in `applyPersistedHydration` is gone. The first one, where the file is read, already assumes that the provider is available. Source: approved plan.
- Decision: a saved OpenCode, Cursor or Grok model stays even if the known list doesn't have it. The list can be missing at a launch, or older than the choice. What happens to an unlisted model at the send differs. The app refuses a Cursor or Grok model that still isn't in its list. For OpenCode it doesn't check its own list. It opens the session, and if the list that OpenCode reports there doesn't have the model either, the run fails before the app sends the model or the message. A Codex model goes to Codex unchecked. Source: approved plan for keeping the model, the code for the send.
- Decision: this replaces the line in #422 that a model its provider no longer offers is still replaced. The app doesn't replace a saved choice when it loads a chat or when a provider connects or disconnects. The ledger `2026-12-25-port-2270-claude-code-model-discovery.md` decided the same for Claude. Source: approved plan.
- Decision: "Default" still becomes the model that the provider names, because it isn't a choice of a model. Claude keeps its check, so a malformed saved ID still becomes the default. Source: approved plan.
- Decision: the last used model and a model set through MCP follow the same rule, because they use the same flag, `preserveUnavailableAgent`. An MCP call that names a model still needs a connected provider, and for every provider except Codex a listed model. A Codex model may be unlisted. Source: approved plan.

## 2. A disconnect moves only an untouched new chat

- Decision: when providers connect or disconnect, the app may move only a new chat without a file, typed text or attachments. `isUntouchedNewChat` replaces the three conditions that were there. Source: approved plan.
- Decision: a chat whose provider can still be switched says "Pick another provider in the model menu, or connect it in Settings." The old text, to fork or start a new chat, stays for a locked chat and for one that hasn't loaded, where the app doesn't know yet whether the provider is locked. Source: approved plan, the second case is the builder's judgment.
- Decision: while the provider is away or Codex is signing out, the reason stays above the disabled Send button and in its tooltip. The box sits above the button row, because that row has no room for it in a narrow window. Source: review for the reason, builder's judgment for the place.
- Decision: the composer takes "can't send" from the reason itself, so a provider can't block Send without a reason. It now refreshes when a Codex sign-out starts or fails, because Codex still counts as connected during a sign-out. If the sign-out fails and Codex stays connected, the sign-out reason goes away. Source: review.
- Decision: a new reason replaces the Send button, which closes an open tooltip. A tooltip keeps the text it opened with. The shared tooltip code stays as it is, because closing on every text change would also close, for example, the context usage tooltip at each update. Source: review for closing it, builder's judgment for doing it only here.
- Evidence, for both items: without the change, the four new tests fail on what the app replaced. A Claude chat opened on Opus instead of Sonnet High, a Codex chat lost its model and effort, the unsent handoff moved to Codex and its message was accepted with Codex selected, and the saved OpenCode, Cursor and Grok models became a default or listed one. A fifth new test simulates a Codex sign-out by turning the app's sign-out block on and off, with Codex connected and without a run. It fails without the reason, and also without the refresh. No test delivers a message to a provider. With the change, all 433 tests pass in the 17 suites on saved chats, handoffs, model lists, sends and the sign-out. Lint and the `RepoPrompt` build pass.
- Deferred: a model picked in a new chat that has nothing else doesn't count as touched until picks are saved, which is #453.
- Deferred: a model picked in the composer's menu can still be saved as "Default" if the provider's list changes while the menu is open. This is older than this change, and the review found it in the code for Grok.
- Deferred: the live check in the debug app. It leaves out the Codex sign-out, which only the unit test covers.
