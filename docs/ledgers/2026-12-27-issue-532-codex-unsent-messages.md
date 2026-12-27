# Stop returns only unsent Codex messages

Refs #532

I want a message Codex accepted during a reply to stay in the chat once. When Stop returns a refused message, I want its ordinary request out of the saved chat.

| Item | Outcome | Session | Commit |
| --- | --- | --- | --- |
| 1. Guard requests that already have replies | done | Guard requests that already have replies | `fix(transcript): keep answered requests when withdrawing unsent input` |
| 2A. Honor Codex receipts on both attempts | done | Honor Codex receipts on both attempts | `fix(codex): keep an accepted steer out of the fallback queue` |
| 2B. Return refused drafts and remove only their requests | pending | Return refused drafts and remove only their requests | |

## 1. Guard requests that already have replies

I followed upstream PR 2107's order and separated request removal from its callers. I kept each disputed row when the stored turn has activity or a later live reply could move to a different request. Using the Claude helper for each ID merged two replies when I rebuilt the transcript.

I also kept pending requests when a hidden question occupied the first turn. In a controlled rebuild, removing the pending request made its neighbor appear twice. A leading reply gets its own slot so it stays before the next request.

All five new withdrawal tests failed before the fixes. All eight tests in `AgentTranscriptProjectionBuilderTests` passed afterwards, as did formatting, lint and the app build.

## 2A. Honor Codex receipts on both attempts

Following upstream PR 2112, I treat a receipt on either attempt as final. In a simulation using build 83’s source, Stop returned a message the controller had accepted on a third turn. I now acknowledge the send immediately and keep a second refusal's own reason if the message enters the queue.

I check the chat, controller, thread and turn after readiness and before retrying. I allow a matching turn to start while the message waits. After a receipt I update the status only if the same run is still active. The queue still reserves images when it claims a message, so I kept cleanup for that reservation.

When the controller leaves delivery uncertain, I keep the request and its files and report that Codex may have received the message. That can include cancellation before the controller writes. I left the transport alone. With a simulated controller I saw an accepted image disappear on completion. The app now keeps that file after completion and after Stop.

I ran 125 tests across the startup snapshot, ticket, settlement and MCP routing suites. All passed, along with formatting, lint and the app build. I stopped before wiring saved request removal. This step added 231 source lines and removed 273, above my estimate of 95 additions.
