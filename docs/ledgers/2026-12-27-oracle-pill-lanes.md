# Oracle lanes in Agent Mode

I want to read each Oracle’s answer and stop one Oracle while the others keep answering. I started by measuring how often a word in one chat updates the other transcripts.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Limit stream updates to the open transcript | done | `perf(oracle): limit streaming updates to the displayed chat` |
| 2. Show the latest group and each lane’s status | pending | |
| 3. Open the selected transcript and guard its actions | pending | |
| 4. Stop the selected lane | pending | |

## 1. Limit stream updates to the open transcript

I measured `ChatMessagesView.body` in three offscreen SwiftUI transcripts with three controlled provider streams. One transcript showed the current chat and two showed other chats. I warmed up all three and checked that the counts stayed at zero before each sample. I discarded a preliminary run with unrelated updates.

At `76b9db885`, one word in the current chat made SwiftUI evaluate all three bodies. After the change it evaluated just that chat’s body once. A word in a second chat also went from three evaluations to one. I got the same counts for a reasoning update in each chat. This measures view updates. I still need to check scrolling and responsiveness in the running app.

I removed the temporary view counters. `testStreamDeltasNotifyOnlyTheAddressedTranscript` checks that only the addressed chat gets a notification for each word or reasoning update. I keep broad notifications for changes to the message list. On macOS 15 and later I use the distance from the bottom to show the scroll button. I fixed the popover height to prevent resizing as lines wrap. I kept the visibility check on macOS 14 because the scroll geometry API is unavailable there.

I fixed two problems I found on review. The input estimate now updates when a stream ends, and changing chats schedules a fresh scroll in the destination. All 14 tests in `AgentOraclePillRoutingTests` passed, along with `testGroupLaneStopAndProviderFailurePreserveTheOtherAnswer`.
