# Grouped Oracle replies and exports

I want a caller to get each Oracle's answer even when another Oracle fails or the full reply is too long. Each Oracle has its own chat, called a lane. This part of the port from upstream PRs 884 and 1341 prepares the reply. The app still asks one Oracle.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Format, export and shorten a grouped reply | done | `feat(oracle): keep every lane in grouped replies and exports` |
| 2. Summarize a grouped reply in a saved transcript | pending | |

## 1. Replies and exports

I use the same formatter for the reply and the file so they list the same lanes in the same order. The last line lets a caller tell whether it received every answer. I count the entire formatted reply against the agreed limit of 20,000 estimated tokens because Context Builder's prompt alone can exceed it.

I put the file path first in the short reply. I read each lane's status from the encoded reply because the short reply omits the answers that the full result decoder requires. A lane keeps its completed status even after its text moves to the file.

I ran `OracleGroupReplyTests` with three deliberate regressions. The tests caught a missing second lane, unfinished text left in the short reply and a change to the instruction for reading one answer. All three passed after I removed those changes.

I compared replies, exports, instructions and transcript summaries with the same 18 cases on `8e3e7e44e`. The captures matched byte for byte across chat, plan and review, with both successful and failed replies.
