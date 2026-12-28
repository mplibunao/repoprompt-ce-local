# Keep unsent messages with the chat

Fixes #460 and #511

| Item | Outcome | Commit |
| --- | --- | --- |
| Save the unsent message with the chat and restore it when the chat opens | done | `fix(agent-mode): keep unsent messages with the chat` |

**Decision I started from:** what I typed and attached and haven't sent is saved with the chat and comes back when I open the chat again. Build 84 must still open the chat file. A missing image is dropped quietly, the text never is.

## What I found

The unsent text, images, tagged files and workflow lived only on the tab's session object. Archiving removes that object, and closing a window removes them all. Archiving saved the chat first, but the file had no place for the message, and typed text alone didn't count as a change. Closing a window and switching the workspace didn't start a save until #603.

The issue says that the text of the archived chat is always gone. For the chat on screen that isn't so: the editor stores its text again when it leaves the tab, and it survives in memory until the app quits or the workspace changes. The text of a chat in the background and everything attached are gone at once.

Upstream `main` at `f9144ef72` saves the messages waiting in its queue under `pendingComposerQueueRecovery` and restores them through the function that returns a refused message to the composer. A typed draft isn't in that queue. I also use an optional key in the chat file and the same function for the way back.

## What I decided

- **No save while typing.** `needsSave` compares the composer with the message in the file. Marking the chat as changed at each key press would write the whole chat at every pause and would keep postponing the saves of a running reply.
- **The copy from #603 takes the unsent message along.** A workspace switch or a window close copies a chat when it drops its session, after the run has stopped, because stopping can put queued messages back in the composer. The copy is now taken if `needsSave` says so, and no longer only for `isDirty`. Quitting uses the same code.
- **The copy is also taken while a save of the chat is still running.** A second review found the gap: a save starts right after I clear a draft, and before it ends I type the same draft again. `needsSave` compares with the file from before that save and didn't see a change, so only the empty composer was written.
- **Closing a window first loads a chat that's still loading** if something was typed in it, because only a loaded chat can be saved. A workspace switch doesn't wait for a load.
- **The text isn't doubled.** When the editor leaves an archived tab, it stores its text for that tab again. The restore skips the saved text if the composer's text already starts with it. Text typed while the chat loads goes below the saved text.
- **A chat whose file can't be read** keeps its text with the tab until the app quits, because the file must not be overwritten.
- **A link that opens another chat in the tab leaves the message with its own chat.** A review found that the text and the workflow stayed in the composer, so the next save would have written them into the linked chat's file. The first chat is now copied right before the tab gets the other one, with the same function as at a switch, and the composer is cleared. The editor on screen still holds the old text at that moment, so nothing it stores counts until it shows the linked chat's draft. If the first chat isn't loaded, it can't be saved. Its text then stays in the composer and becomes part of the linked chat, because the alternative is to lose it. In a tab without a chat, what I typed stays there too.
- **The format version doesn't change.** `AgentSession.swift` and `AgentSessionDataService.swift` hadn't changed since build 84. In a throwaway test, that code opened a chat file with the new key, both as a full chat and as a sidebar entry.

## Image copies

`AgentAttachmentStore` puts the copies in `agent_attachments` in the system's temporary folder. The app deletes only copies of sent images. macOS deletes files there that haven't been used for three days, according to the settings of its `com.apple.bsd.dirhelper` job, so I lose an image if I leave its chat archived for longer. Upstream has since moved kept images into a folder per chat, with size limits and its own cleanup. I left that for a separate change.

## Left out

- A workspace switch loses what I typed in a chat that was still loading.
- If the app crashes less than a second after I send a message, the message can come back as unsent text.
- The copy of an image that I attach and then discard stays in the temporary folder until macOS clears it.
- A tab without a chat has no file to save to. Its text stays with the tab until the app quits, and its images and tagged files are lost.

## Evidence

The tests are in `AgentTranscriptRestorationBindingTests`. They use a real window and the chat's file on disk:

- `testArchivedChatComesBackWithItsUnsentMessageOnce` archives a chat with text, two images, a tagged file and a workflow, deletes one image copy, and restores the chat.
- `testDraftTypedDuringALoadJoinsTheSavedOne` types and archives while the chat still loads.
- `testClosingTheWindowKeepsAMessageGivenBackToTheComposer` closes the window and opens the chat in a second one.
- `testArchivingAChatThatCouldNotBeLoadedLeavesItsFile` now also checks that the typed text stays with the tab.
- `testSwitchingWorkspacesAndBackKeepsTheUnsentMessage` types, switches the workspace and comes back.
- `testSwitchingDuringASaveKeepsTextThatWasClearedAndTypedAgain` switches the workspace while a save without the text is still writing, and comes back.
- `testClosingTheWindowDuringALoadKeepsTheTypedText` types and closes the window while the chat still loads.
- `testLinkToAnotherChatInTheTabLeavesTheUnsentMessageWithItsOwnChat` opens another chat in the tab by link, with and without an unsent message of its own, and checks both files.

The first four failed without the change, with nine failed assertions. The test for a running save failed while the copy depended on `needsSave` alone: the chat came back with an empty composer. The other two tests for switching and closing failed on top of #603 as long as a dropped chat was only copied for `isDirty`. The test for links failed without its change: the first chat's text and workflow were in the linked chat's file and missing from its own. With the change all eight pass, and so do all 528 tests of the related suites for starting runs, the composer, workspace switches, saved sessions and the sidebar. Formatting, lint and the product build passed.

The debug app hasn't been checked yet.
