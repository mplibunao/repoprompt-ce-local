# Stop returns only unsent Codex messages

Refs #532

I want a message Codex accepted during a reply to stay in the chat once. When Stop returns a refused message, I want its ordinary request out of the saved chat.

| Item | Outcome | Session | Commit |
| --- | --- | --- | --- |
| 1. Guard requests that already have replies | done | Guard requests that already have replies | `fix(transcript): keep answered requests when withdrawing unsent input` |
| 2A. Honor Codex receipts on both attempts | pending | Honor Codex receipts on both attempts | |
| 2B. Return refused drafts and remove only their requests | pending | Return refused drafts and remove only their requests | |

## 1. Guard requests that already have replies

I followed upstream PR 2107's order and separated request removal from its callers. I kept each disputed row when the stored turn has activity or a later live reply could move to a different request. Using the Claude helper for each ID merged two replies when I rebuilt the transcript.

I also kept pending requests when a hidden question occupied the first turn. In a controlled rebuild, removing the pending request made its neighbor appear twice. A leading reply gets its own slot so it stays before the next request.

All five new withdrawal tests failed before the fixes. All eight tests in `AgentTranscriptProjectionBuilderTests` passed afterwards, as did formatting, lint and the app build.
