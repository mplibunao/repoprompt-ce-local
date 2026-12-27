# Oracle history after a workspace rename

I want to reopen and continue Oracle chats saved under either workspace name. This part of #498 builds on #571 and the group counting rule from #546.

| Item | Outcome | Commit or follow-up |
|---|---|---|
| 1. List chats without deleting files | done | Keep older Oracle chats on disk when listing workspace history |
| 2. Save each chat in its original folder | done | Save Oracle chats in the folder I opened them from |
| 3. Restore and open the requested conversation | done | Restore the requested Oracle chat even when the list omits it |
| 4. Continue the original group | done | Continue a saved Oracle group only after checking every chat |
| 5. Recheck queued saves and deletes | done | Recheck the workspace before saving or deleting an Oracle chat |

## 1. List chats without deleting files

I used the workspace ID lookup from #571 and counted populated folders before choosing a copy. With two populated folders I show both histories once per chat ID. With one I apply the display limit to conversations and keep whole groups for running requests and bindings in open or stashed tabs. Past the limit I read each group header because a later chat can identify an earlier one as a lane (one model's chat in the group). Listing leaves the files untouched.

With the revised `testHistoryLimitKeepsOrDropsWholeOracleGroups` and the source from `0ad48fb53`, 11 file checks failed. It caught three missing lanes past the limit and two more after their group stopped running. I checked file contents after both listings and the order of the visible rows. All 45 tests passed across `ChatHistoryJSONOnlyTests`, `WorkspaceSessionHistoryTests` and `DebugProfilePersistenceIsolationTests`.

## 2. Save each chat in its original folder

When I find one workspace document, I use its folder as the primary folder for new chats. For duplicate IDs I follow #571. I open a copy outside the primary folder first, preferring the current name and then sorting by path. If that copy fails to load, I leave the other one alone. Edits go to the file I opened.

Before each write I rebuild the location. I check the folder's workspace document when present, the folder and file types, the path within the profile and the filename.

### Check which Oracle file I open and save after another rename

I temporarily broke the lookup, save and display rules in a disposable test profile. I saw 18 failed checks in six tests. In a separate run I skipped the read before saving. The corrupt file changed and two checks failed. I then put the original code back. With two new tests, all 156 passed across nine suites.

| Rule I changed for the test | What failed |
|---|---|
| Accept another chat's readable file when renaming a chat before loading its messages | The rename changed that file's contents. |
| Skip a corrupt first choice in favor of its twin | The list and exact lookup returned the twin. A save changed its contents. |
| Choose the file again on save | After the second rename, I saved another edit to the wrong copy. |
| Change the destination for new chats | All three rows failed. I expected the current name with several documents, the first folder by path when neither a document nor the current folder existed, and the configured folder with custom storage. |
| Lift the limit only for duplicate IDs | I saw only 50 of 52 distinct chats in the two folders. |
| Keep only bound groups past the limit | The bound single chat disappeared. |

### Switching chats

I load the transcript before switching chats or saving a new title. If two requests open the same chat, the second can use the first one's result and keep any live edits. If the chat changes during a save, I save it again on the next request even if the messages now match the row in memory. Otherwise I could mistake a later edit for the text I wrote.

On `a0ee3785b`, `testRenamedWorkspaceSavesOpenedChatsInPlaceAndNewChatsBesideTheDocument` failed four checks. I saved a new chat twice and both writes went to the wrong folder. After I renamed the workspace back, an edit went to the wrong copy and changed the file I expected to keep intact.

`testRepeatedStubLoadKeepsTheLiveEdit` caught a second open returning no chat. `testTabSwitchKeepsTheLoadedTranscriptUntilDisplay` caught a switch to the right chat with an empty message list. The same test caught a stale prompt selection. I keep the incoming chat loaded until the switch finishes and restore its latest controls. All 154 focused tests passed across nine suites.

### Keep the bound Oracle group visible when I reopen a workspace

Restoring the tabs posted a change before the workspace listener received its snapshot. The tab handler could create a blank chat and replace the saved ID. The history limit then hid both answers in the group. I let the workspace finish restoring its chats before I handle a tab change.

On `679ebf268` I reopened a workspace with 60 newer chats on another tab. The listener received the wrong ID, the window picked the wrong chat and neither lane qualified for the Oracle button. With the fix I got both lanes, the original primary chat and 50 newer chats.

Creating the blank chat also forced a save of the chat I was leaving. I ran a temporary test with a question and an answer on `0ad48fb53`. The text matched, but both message timestamps, the save time and the file bytes changed. I repeated the test after the tab fix and the file matched byte for byte.

## 3. Restore and open the requested conversation

If the list misses the chat bound to the tab, I look up its UUID before choosing another chat. I also load the saved answer when I open a link or send a follow-up by ID. Reading the log alone leaves the list and selection unchanged. After waiting for disk I check the tab, workspace and request again. I keep any newer selection. Switching tabs cancels a display request but lets a background lookup finish.

With the source from `0e8caad57`, four tests failed nine checks. Restore skipped the chat beyond the first 50, a late result changed the binding, the generated answer was blank and the log missed the chat. Separate runs caught a cancelled popover lookup registering the chat and a follow-up that refused an unlisted chat. In the race tests I reproduced a send after an owner change, a stale selection replacing a newer one and a background read failing on a tab switch. All 162 tests passed across nine suites after the fixes.

### Continue a bound Oracle chat after switching workspaces

On `294981bce` I switched workspaces and sent a follow-up from the connection still bound to the earlier tab. In `testOracleSendContinuesTheBoundChatAfterSwitchingWorkspaces`, `oracle_send` couldn't find the chat by ID. I now look up an ordinary chat there in the background. After the read I check that the window still shows the same workspace, the tab still belongs to the original workspace and the binding hasn't changed.

I used a simulated provider reply and found the earlier answer, follow-up question and new answer in the original file. The second workspace kept its tab, prompt text and displayed chat. In a separate test, `oracle_send` refused a request without the chat's Agent Mode owner. The run that created that chat continued it through `ask_oracle`.

In one run of `testExplicitSendRefusesAnOwnerChangeDuringLookup`, the displayed chat differed from the one I created during setup. Workspace restoration could still replace that chat. I now wait for restoration before I create the test tab. All 66 tests in the suite passed, then all 167 tests across nine suites.

## 4. Continue the original group

I check the file for each chat before refreshing any of them. I keep local edits. A follow-up by a secondary ID still activates the primary and uses the original models in order. If the primary is already on screen, I bind it to the tab. If the binding changes during the switch, I stop before sending and release the group for a retry.

After item 3, `testGroupChecksAllChatsBeforeContinuingAndRefreshesCleanCopies` caught two extra submissions and changes to both files. `testOracleSendKeepsTheDraftAndContinuesTheOriginalRoster` caught two extra submissions after a binding change. My first fix refused a valid retry when the primary was already on screen. The retry now works with a different binding and the next implicit send works after I clear the binding.

I also reproduced a send after a secondary switched files during the first read and a send that restored a row removed during loading. I now read from the original files and check the registered chats again before updating the list. The background test caught a refusal when the tab briefly gained focus during lookup. I keep the request's original choice about switching tabs. All 65 tests in `MCPOracleCompletionPolicyTests` passed.

## 5. Recheck queued saves and deletes

A delete rebuilds and rechecks its location, as a write does. I use the workspace's current name and storage setting when the queued write starts.

On `6f78da706`, `testQueuedSaveUsesCurrentWorkspaceStorage` failed its destination check and `testDeleteRequiresTheSelectedChat` failed its file contents check. I paused the file queue to change storage while a save waited. With the fix I read the chat from the new location. In the delete test I confirmed the file matched byte for byte after a refused delete. All 168 tests passed across nine suites.

## Share the Oracle restore and follow-up test fixtures

I combined the two tab switch cases and the two generated answer cases. I open the same saved answer by short ID and UUID in the popover test. I reset the binding before each generated answer case. The restore test now loads the workspace and shows a newer answer before I bind the tab to the earlier one.

The first run timed out in `testCancelledPackagingTurnCannotStopItsReplacement` while I waited for the first question to finish packaging. It passed alongside five related tests. I then ran all nine suites again and all 166 tests passed.

## Limits

#556 covers sending after a failed load on other paths. If I save the same chat from two windows, I keep only the last save.
