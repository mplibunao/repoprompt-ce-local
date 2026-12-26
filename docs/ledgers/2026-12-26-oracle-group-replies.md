# Grouped Oracle replies and exports

I want a caller to get each Oracle's answer even when another Oracle fails or the full reply is too long. Each Oracle has its own chat, called a lane. This part of the port from upstream PRs 884 and 1341 prepares the reply. The app still asks one Oracle.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Format, export and shorten a grouped reply | done | `feat(oracle): keep every lane in grouped replies and exports` |
| 2. Summarize a grouped reply in a saved transcript | done | `feat(agent-mode): preserve Oracle counts and outcomes in transcripts` |

## 1. Replies and exports

I use the same formatter for the reply and the file so they list the same lanes in the same order. The last line lets a caller tell whether it received every answer. I count the entire formatted reply against the agreed limit of 20,000 estimated tokens because Context Builder's prompt alone can exceed it.

I put the file path first in the short reply. I read each lane's status from the encoded reply because the short reply omits the answers that the full result decoder requires. A lane keeps its completed status even after its text moves to the file.

I ran `OracleGroupReplyTests` with three deliberate regressions. The tests caught a missing second lane, unfinished text left in the short reply and a change to the instruction for reading one answer. All three passed after I removed those changes.

I compared replies, exports, instructions and transcript summaries with the same 18 cases on `8e3e7e44e`. The captures matched byte for byte across chat, plan and review, with both successful and failed replies.

## 2. Saved transcripts

I keep two counts in the 2,048-byte summary. Saving every lane would leave less room for the chat ID and mode. A direct reply keeps the primary chat so I can continue the group. For Context Builder I want to open the first chat that answered, so I use the primary only if it answered or none did.

I found that a completed Agent Client Protocol (ACP) call could hide a partial failure and lose both counts. I read the group inside `rawOutput` before the generic ACP summary drops the lanes. When discovery succeeds, I use the outcome of the follow-up for the transcript status.

I reproduced the missing counts, wrong chat ID and success status in `OracleGroupReplyTests`. The fixed summaries kept the counts and chat ID through a second save without keeping answer text. I also checked the status on the original result and after saving it.
