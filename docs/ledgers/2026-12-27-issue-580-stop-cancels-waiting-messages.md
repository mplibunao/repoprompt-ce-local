# Stop cancels waiting Codex messages

Fixes #580

I want a Codex chat to stay stopped when messages are waiting behind another send.

| Item | Outcome | Session | Commit |
| --- | --- | --- | --- |
| 1. Cancel waiting sends on Stop | done | Stop waiting Codex messages before they start a turn | `fix(codex): cancel waiting messages when I press Stop` |

## 1. Cancel waiting sends on Stop

I limited #580 to Stop after the app checks the run and chat. Tab close and sign-out also call the run service, so I left that shared path alone. I register each waiting submission when it gets its ticket. Either Stop or dispatch takes it once. Stop takes the newest first because the existing cancellation path puts each draft above the text already there.

I tell an automated caller about cancellation immediately. I wait for any send in progress to finish before adding the error to the chat. Adding it sooner could make it look like a reply and keep an unsent request in history. If nothing is in progress, I add the error during Stop so a later change of chat can’t hide it.

With a simulated controller I paused a send at readiness. Before the fix, the first waiting message started a new turn after Stop. Neither waiting draft came back. The automated caller timed out. After the fix I got all three drafts back once, in order above newer typing. Only a fresh send started a turn. I reopened both chats and found only the original user request and, in the automated case, one error with the unsent message.

All 146 focused tests passed, including the startup and steering suites. Formatting, lint and the app build passed too.
