# Chat defaults and Context Builder follow-ups

In #451, opening a saved chat changed which model I got in an empty tab and which Oracle answered a Context Builder follow-up.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Start a fresh chat | done | `fix(chat): start fresh chats with the configured model` |
| 2. Choose the Oracle for a follow-up | done | `fix(context-builder): use the workspace Oracle for follow-ups` |

## 1. Start a fresh chat

A saved chat supplies its own model while it’s open. For #451 I used the Built-in Chat default for a new chat, including one created in the background. When I open an idle blank on screen, I refresh its stored model and release the saved chat’s temporary model override. Even when the models match, the override would hide the next settings change. I left the order of saves alone.

I kept the existing behavior when I leave and reopen an unsaved blank. It shows the model it started with and ignores later changes to the default until I pick a model.

Before the fix, two tests in `AIModelPreferenceRegressionTests` showed the saved model leaking into new tabs and a reused blank ignoring a new default. All 12 tests in the suite passed in the final run, including the return to the saved chat and the check of its messages on disk.

## 2. Choose the Oracle for a follow-up

I followed upstream PR 884 and bound the picker to the Oracle setting. When I sync Built-in Chat with Oracle, picking a different Oracle also replaces a restored chat’s model. I capture the Agent Models profile for the workspace when the follow-up starts so that a later edit can’t redirect the request. MCP still captures its Oracle choice at the start of discovery.

I check for a usable Oracle before Review reads the Git diff. A refused Regenerate replaces the preview with an error because the view shows either an error or a ready preview. I can read the prior answer in its chat.

In `ContextBuilderFollowUpFinalizationMonitorTests`, Review used the saved chat’s model when the workspace had no Oracle. On retry it used the chat default. After the fix, Review clears the stale follow-up chat ID and stops before sending the prompt. The retry uses the Oracle I chose at launch even if I change it immediately. All 10 tests in this suite passed alongside the 12 model preference tests, for 22 in total.

When I checked `9a273be4e` in the debug app, every follow-up used the right Oracle, but the picker kept its old label after a choice in the menu or a change through `app_settings`. The view read the model through `OracleViewModel` without observing changes to it. I subscribed to the planning model alone so the picker and tooltips can refresh without redrawing Context Builder on every prompt edit. I still need to check the rendered label on this revision.
