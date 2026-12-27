# Oracle lanes in Agent Mode

I want to read each Oracle’s answer and stop one Oracle while the others keep answering. I started by measuring how often a word in one chat updates the other transcripts.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Limit stream updates to the open transcript | done | `perf(oracle): limit streaming updates to the displayed chat` |
| 2. Show the latest group and each lane’s status | done | `feat(agent-mode): show each Oracle and its latest status` |
| 3. Open the selected transcript and guard its actions | done | `feat(agent-mode): open the selected Oracle transcript` |
| 4. Stop the selected lane | done | `fix(agent-mode): stop only the selected Oracle` |
| 5. Keep the selected answer open across workspace list refreshes | done | `fix(agent-mode): keep the Oracle popover open on workspace refresh` |
| 6. Keep edits and saved answers with their chats | done | `fix(agent-mode): keep Oracle edits and saved answers with their chats` |

## 1. Limit stream updates to the open transcript

I measured `ChatMessagesView.body` in three offscreen SwiftUI transcripts with three controlled provider streams. One transcript showed the current chat and two showed other chats. I warmed up all three and checked that the counts stayed at zero before each sample. I discarded a preliminary run with unrelated updates.

At `76b9db885`, one word in the current chat made SwiftUI evaluate all three bodies. After the change it evaluated just that chat’s body once. A word in a second chat also went from three evaluations to one. I got the same counts for a reasoning update in each chat. This measures view updates. I still need to check scrolling and responsiveness in the running app.

I removed the temporary view counters. `testStreamDeltasNotifyOnlyTheAddressedTranscript` checks that only the addressed chat gets a notification for each word or reasoning update. I keep broad notifications for changes to the message list. On macOS 15 and later I use the distance from the bottom to show the scroll button. I fixed the popover height to prevent resizing as lines wrap, even with one Oracle. I removed the animations on each message revision and on the scroll button. I kept the visibility check on macOS 14 because the scroll geometry API is unavailable there.

I fixed two problems I found on review. The input estimate now updates when a stream ends, and changing chats schedules a fresh scroll in the destination. All 14 tests in `AgentOraclePillRoutingTests` passed, along with `testGroupLaneStopAndProviderFailurePreserveTheOtherAnswer`.

## 2. Show the latest group and each lane’s status

I count the Oracles on the latest request, even if I change the settings later. I use the model on the answer the outcome points to. When the messages haven’t loaded or the answer is gone, I show the model from that lane’s original configuration. I didn’t add anything to the chat file.

I reproduced two routing problems. A tab without an active Agent Mode session offered another session’s group. Then an answer from the Context Builder window lost its lane buttons when an agent started a newer run. I keep earlier runs of the same Agent Mode session available as history. Every lane must match the workspace, tab, group, session and run of the chat that opened the popover. I keep the original lane numbers when a chat fails that check.

I track which Oracles are still answering in the window that sent the request. A lane that finishes early reads “Settled · awaiting group” until the last save. I cancelled a request before any lane started and saw “answering” on all three during the save. I now clear that status for every lane before saving a cancelled request. After a restart I show “No result saved” if request IDs are missing or disagree. All 19 tests in `AgentOraclePillRoutingTests` passed.

## 3. Open the selected transcript and guard its actions

I keep one popover open and load the chosen chat without changing the tab’s active chat. Before showing the answer I check that the request is still current and the chat still belongs to the same group, workspace, tab and run. I pin the chat during the switch so the old transcript can release its chat without unloading the one I just opened.

I reproduced a short ID opening a different session’s group. I now check the session ID before opening the link. I also dismiss a popover that loses its chat and release the pin when I close it. View in Chat keeps its read-only policy across lane changes. When I open the group from the pill, I offer Edit and Fork only for the tab’s current chat.

I caught two changes to single-Oracle chats in the tests. I’d disabled actions when another chat was current and hidden older chats with no workspace ID. I restored both behaviors. All 22 tests in `AgentOraclePillRoutingTests` passed. I still need to check rapid switching and dismissal on screen.

## 4. Stop the selected lane

I show Stop only for a streaming lane in the standard popover. I require an exact match with the active session and run. I capture the chat ID and query ID together. I use `cancelStreaming(in:ifActiveQueryIs:)` so an old click can’t cancel a later question in the same chat.

In `testStopLeavesTheSiblingAndTheNextQueryAnswering`, both streams were active and the Stop action was missing before the change. I stopped the second Oracle and sent another word to the first. Its transcript gained the word. I then started a new query in the second chat and called the old action again. The new query kept running. I checked that Stop doesn’t appear on a read-only route or for a different run. All 23 routing tests passed.

### One visible transcript

I repeated the measurement on the second display with three controlled streams and one visible transcript. I mounted the popover content inline alongside the status pills, session list and open Context Builder drawer. I sent one word at a time, three times per lane with the first chat visible, then again with the second. WindowServer confirmed that no other window covered the transcript. I checked that the answer showed each new word.

| SwiftUI body evaluations per word | Before at `d3c104c78` | After all four changes |
| --- | --- | --- |
| Transcript when its Oracle sends a word | 1 | 1 |
| Transcript when another Oracle sends a word | 1 | 0 |
| Other views I measured outside the transcript, for any word | 6 | 0 |

Before the change I counted one update each for the status row, the Oracle, Context and Workflow pills, the Context Builder tab and the builder view. The sessions sidebar and session list stayed at zero. The new lane buttons also stayed at zero. After the change only the visible answer and its controls updated. I removed the counters after checking all 36 samples. I still need to check the native popover under sustained output in the debug app.

## 5. Keep the selected answer open across workspace list refreshes

When I rename a workspace in another window, `reloadWorkspacesFromDisk` can publish the same active workspace ID again. The popover closed even though I was still reading an answer in that workspace. I first compared the published ID with the workspace of the open chat. This keeps the answer open whether I clicked the pill or followed a link. I still dismiss the popover when I switch workspaces.

I opened a standard popover for a streaming chat in an offscreen window. At `34ccb05ee` the chat lost its pin when I assigned the same workspace. With the fix it kept the pin until I switched workspaces. I removed the temporary window setup. `testStandardPopoverSurvivesWorkspaceRefreshButClosesOnWorkspaceChange` now checks that a refresh preserves the selected chat ID and a workspace change invalidates the pending request.

## 6. Keep edits and saved answers with their chats

Fork copies message IDs. I opened a draft on the first question, forked its answer and submitted the old draft. The fork lost both original messages. I also reproduced an old draft cancelling a new query in the same chat. Submit and ⌘⏎ now share one button. Before sending, I check that the chat I edited is still current, allows edits and has no active stream. I close the editor when the chat loses permission.

I saved three answers and 50 newer chats, then reopened the second answer by its short ID. I saw “No result saved” on the only button. I now read the missing headers by UUID and check each one against the opening chat before showing the group. I loaded the chosen answer and got all three statuses. The other two chats stayed unloaded. A header from another run didn’t get a button.

I reproduced a stale request ID by saving a newer turn through a second writer. When I leave a workspace I forget the local ID only if the group is idle and every lane saved that turn. I also found that publishing the same workspace ID during a load discarded the first click. I now ignore workspace notifications that repeat the same ID.

In an offscreen SwiftUI panel I opened Edit and forked the answer. Submit disappeared and both chats kept their message IDs. I also opened Oracle 2 while it was already streaming. Before the change, automatic scrolling stayed off and none of the buttons reported the selected accessibility trait. Afterward, automatic scrolling turned on and only Oracle 2 reported that trait. I removed the panel. The 200 ms delay can still postpone scrolling during sustained output. I still need to check that in the native popover.
