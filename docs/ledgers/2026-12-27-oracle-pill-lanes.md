# Oracle lanes in Agent Mode

I want to read each Oracle’s answer and stop one Oracle while the others keep answering. I started by measuring how often a word in one chat updates the other transcripts.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Limit stream updates to the open transcript | done | `perf(oracle): limit streaming updates to the displayed chat` |
| 2. Show the latest group and each lane’s status | done | `feat(agent-mode): show each Oracle and its latest status` |
| 3. Open the selected transcript and guard its actions | done | `feat(agent-mode): open the selected Oracle transcript` |
| 4. Stop the selected lane | pending | |

## 1. Limit stream updates to the open transcript

I measured `ChatMessagesView.body` in three offscreen SwiftUI transcripts with three controlled provider streams. One transcript showed the current chat and two showed other chats. I warmed up all three and checked that the counts stayed at zero before each sample. I discarded a preliminary run with unrelated updates.

At `76b9db885`, one word in the current chat made SwiftUI evaluate all three bodies. After the change it evaluated just that chat’s body once. A word in a second chat also went from three evaluations to one. I got the same counts for a reasoning update in each chat. This measures view updates. I still need to check scrolling and responsiveness in the running app.

I removed the temporary view counters. `testStreamDeltasNotifyOnlyTheAddressedTranscript` checks that only the addressed chat gets a notification for each word or reasoning update. I keep broad notifications for changes to the message list. On macOS 15 and later I use the distance from the bottom to show the scroll button. I fixed the popover height to prevent resizing as lines wrap. I kept the visibility check on macOS 14 because the scroll geometry API is unavailable there.

I fixed two problems I found on review. The input estimate now updates when a stream ends, and changing chats schedules a fresh scroll in the destination. All 14 tests in `AgentOraclePillRoutingTests` passed, along with `testGroupLaneStopAndProviderFailurePreserveTheOtherAnswer`.

## 2. Show the latest group and each lane’s status

I count the Oracles on the latest request, even if I change the settings later. I use the model on the answer the outcome points to. When the messages haven’t loaded or the answer is gone, I show the model from that lane’s original configuration. I didn’t add anything to the chat file.

I reproduced two routing problems. A tab without an active Agent Mode session offered another session’s group. Then an answer from the Context Builder window lost its lane buttons when an agent started a newer run. I check the group and the selected chat’s workspace, tab, session and run. I keep the original lane numbers when a chat fails that check.

I track which Oracles are still answering in the window that sent the request. A lane that finishes early reads “Settled · awaiting group” until the last save. I cancelled a request before any lane started and saw “answering” on all three during the save. I now clear that status for every lane before saving a cancelled request. After a restart I show “No result saved” if request IDs are missing or disagree. All 19 tests in `AgentOraclePillRoutingTests` passed.

## 3. Open the selected transcript and guard its actions

I keep one popover open and load the chosen chat without changing the tab’s active chat. Before showing the answer I check that the request is still current and the chat still belongs to the same group, workspace, tab and run. I pin the chat during the switch so the old transcript can release its chat without unloading the one I just opened.

I reproduced a short ID opening a different session’s group. I now check the session and run when I follow a chat link or select a lane. I also dismiss a popover that loses its chat and release the pin when I close it. View in Chat keeps its read-only policy across lane changes. When I open the group from the pill, I offer Edit and Fork only for the tab’s current chat.

I caught two changes to single-Oracle chats in the tests. I’d disabled actions when another chat was current and hidden older chats with no workspace ID. I restored both behaviors. All 22 tests in `AgentOraclePillRoutingTests` passed. I still need to check rapid switching and dismissal on screen.
