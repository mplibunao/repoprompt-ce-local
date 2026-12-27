# Stop returns only unsent Codex messages

Refs #532

I want a message Codex accepted during a reply to stay in the chat once. When Stop returns a refused message, I want its ordinary request out of the saved chat.

| Item | Outcome | Session | Commit |
| --- | --- | --- | --- |
| 1. Guard requests that already have replies | done | Guard requests that already have replies | `fix(transcript): keep answered requests when withdrawing unsent input` |
| 2A. Honor Codex receipts on both attempts | done | Honor Codex receipts on both attempts | `fix(codex): keep an accepted steer out of the fallback queue` |
| 2B. Return refused drafts and remove only their requests | done | Return refused drafts and remove only their requests | `fix(codex): withdraw unsent requests before returning the draft` |
| Follow-up. Cancel before dispatch and clear stale retries | done | Return refused drafts and remove only their requests | `fix(codex): report cancellation before dispatch in the original chat` |

## 1. Guard requests that already have replies

I followed upstream PR 2107's order and separated request removal from its callers. I kept each disputed row when the stored turn has activity or a later live reply could move to a different request. Using the Claude helper for each ID merged two replies when I rebuilt the transcript.

I also kept pending requests when a hidden question occupied the first turn. In a controlled rebuild, removing the pending request made its neighbor appear twice. A leading reply gets its own slot so it stays before the next request.

All five new withdrawal tests failed before the fixes. All eight tests in `AgentTranscriptProjectionBuilderTests` passed afterwards, as did formatting, lint and the app build.

## 2A. Honor Codex receipts on both attempts

Following upstream PR 2112, I treat a receipt on either attempt as final. In a simulation using build 83’s source, Stop returned a message the controller had accepted on a third turn. I now acknowledge the send immediately and keep a second refusal's own reason if the message enters the queue.

I check the chat, controller, thread and turn after readiness and before retrying. I allow a matching turn to start while the message waits. After a receipt I update the status only if the same run is still active.

When the controller leaves delivery uncertain, I keep the request and its files and report that Codex may have received the message. That can include cancellation before the controller writes. I left the transport alone. With a simulated controller I saw an accepted image disappear on completion. For direct sends the app now keeps that file after completion and after Stop. I cover queued images in 2B.

I ran 125 tests across the startup snapshot, ticket, settlement and MCP routing suites. All passed, along with formatting, lint and the app build. I stopped before wiring saved request removal. This step added 231 source lines and removed 273, above my estimate of 95 additions.

## 2B. Return refused drafts and remove only their requests

I followed upstream PR 2107 for queued requests and upstream PR 2111 for typed messages. I remove the saved request before its working row and return the typed drafts in order above newer edits. If a reply or other activity already belongs to a request, I keep that row and explain why. I place the notice beside the affected message so it can't keep the next refused request in history.

I use the same delivery record when the queue takes its first message. Stop can return that message until the controller call starts. After that point I keep the message and its upload and return only the unsent messages behind it. I check the chat and queue entry again after a run ends so a late result can't empty a replacement queue.

With a simulated controller I saved a chat with one delivered request and three refused follow-ups, then stopped the run. Before this change all four requests reappeared on reload. Now only the delivered request reappears. Both typed drafts came back once and the automated message appeared once as an error.

All 116 focused tests passed, along with formatting, lint and the app build. I kept the saved format and the existing timer and workflow rollback. The separate case where a message waiting to enter dispatch can start after Stop is tracked in #580.

## Follow-up. Cancel before dispatch and clear stale retries

If Stop cancels a send before dispatch, I tell the caller it was cancelled. If the chat changed, I return a stale result. When the chat changes during readiness I clear the old retry only if it still matches the one I installed.

I checked the queued image fix in 2B by temporarily leaving its reservation attached. Completion deleted the file and Stop returned the chip. With the reservation detached at the controller call, the file stayed in place in both cases. When the simulated controller threw after dispatch began, the app kept the request and file and returned only the next unsent draft.

After reopening the chat, I found one readiness failure and one retention notice on the unsent follow-up. The first request had neither. The 73 focused checks and the separate run of all 13 settlement tests passed, as did formatting, lint and the app build.
