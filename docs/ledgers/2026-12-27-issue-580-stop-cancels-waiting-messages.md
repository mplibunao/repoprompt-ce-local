# Stop cancels waiting Codex messages

Fixes #580

I want a Codex chat to stay stopped when messages are waiting behind another send.

| Item | Outcome | Session | Commit |
| --- | --- | --- | --- |
| 1. Cancel waiting sends on Stop | done | Stop waiting Codex messages before they start a turn | `fix(codex): cancel waiting messages when I press Stop` |
| 2. Cancel by tab ID and keep unsent instructions visible | done | Stop waiting Codex messages before they start a turn | `fix(codex): keep cancelled requests until their notices are ready` |

## 1. Cancel waiting sends on Stop

I first covered Stop after the app checks the run and chat. I register each waiting submission when it gets its ticket. Either Stop or dispatch takes it once. Stop takes the newest first because the existing cancellation path puts each draft above the text already there.

I tell an automated caller about cancellation immediately. I wait for any send in progress to finish before adding the error to the chat. Adding it sooner could make it look like a reply and keep an unsent request in history. In the first version, when no send was in progress I added the error as soon as I pressed Stop.

With a simulated controller I paused a send at readiness. Before the fix, the first waiting message started a new turn after Stop. Neither waiting draft came back. The automated caller timed out. After the fix I got all three drafts back once, in order above newer typing. Only a fresh send started a turn. I reopened both chats and found only the original user request and, in the automated case, one error with the unsent message.

All 146 focused tests passed, including the startup and steering suites. Formatting, lint and the app build passed too.

## 2. Cancel by tab ID and keep unsent instructions visible

I extended cancellation to the path that window close, managed sign-out and workspace switch use. Only the version that verifies the run and chat marks active MCP tools as stopped. When I cancelled by tab ID with a send on hold, the next message started a turn as soon as I released the send. I now stop waiting messages before cancelling the run. If a message is waiting for a run to start, cancelling that start already handles the message and preserves the startup error. I left tab removal and session deletion alone. Both detach the live session.

In the test, I cancelled two automated messages and bound the tab to another chat before the held send finished. Both messages were missing when I reopened the original chat. I now answer each caller immediately and keep each request in the chat until I can replace it with its error. I write the errors oldest first because a newer error counted as a reply and kept the older request in history.

When no send is in progress, I wait until cancellation has returned queued drafts before adding errors. An earlier error kept a queued draft in the saved chat even after it returned to the composer. I checked the saved chat after stopping just before and just after dispatch authorization. All 148 focused tests passed, including the startup and steering suites.
