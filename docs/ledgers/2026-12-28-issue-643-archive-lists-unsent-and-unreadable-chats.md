# The archive lists chats with only an unsent message, and unreadable ones

Fixes #643 and #461. Builds on [#460](2026-12-27-issue-460-keep-unsent-messages.md).

| Item | Outcome | Commit |
| --- | --- | --- |
| List both kinds of chats in the archive | done | `fix(agent-mode): list unsent and unreadable chats in the archive` |
| Keep an unsent message out of an archive that would lose it | done | `fix(agent-mode): refuse to archive an unsent message the file can't take`, `fix(agent-mode): stop an archive when an unsent message changes` |

The archive goes by the index of chats, a file per workspace that every save updates and that the app rebuilds from the chat files once per launch. An archived chat was listed only if the index knew of a message in it.

## Decisions

- **Saving a chat records in the index whether something is unsent,** so the archive doesn't have to read chat files. A rebuild takes the value from the head of each file, which it reads anyway.
- **A chosen workflow alone isn't an unsent message.** A chat keeps it too, but a tab in which I only chose a workflow is as good as unused, and unused tabs stay out of the archive.
- **The index keeps its version number.** An index from before reads as "nothing unsent" until the next rebuild. A chat that build 86 archived this way appears once the sidebar reads the rebuilt index, which is the second launch or a switch to another workspace and back. With a new version number, every workspace would have to wait for a full rebuild at its first opening.
- **A window keeps the IDs of unreadable chats apart from its entries.** The rebuild already listed those files. A stand-in entry would have been shorter. But everything that reads an entry would have used its made-up agent and Auto Edit setting, and agents would have seen it in their session list.
- **The navigation list opens an archived chat as the sidebar does when a link to it is refused.** It finds archived chats by search and opens them through a link, and a link refuses an unreadable chat without showing why. I kept the link as the first try because it can also connect the chat to a tab that lost its chat ID. Restoring the tab doesn't do that.
- **A chat that couldn't be loaded isn't archived while its message box holds something.** Its file can't take the message. The archive kept only the text, until I quit the app, and dropped images and tagged files. The app refuses the archive with the message it already has for such a chat. A new name alone doesn't stop the archive, because the tab keeps it. If I archive several chats at once and type in one of them while another is being saved, the app keeps them all open.

Upstream PR 2170 lists every archived tab that's linked to a chat. Here a new tab is linked to a chat at once, so that rule would list every unused tab.

## Review

An independent review found two problems and two small points in the first version:

- The navigation list skipped the link for every archived chat, so a tab that lost its chat ID opened empty. It now tries the link first, and falls back only for a tab that's linked to the chat.
- The test for the navigation list could pass without the change to the list. It now checks that the chat's tab is open and no longer archived, and I ran it with only that file reverted.
- No test showed that a chat with messages is still listed. It's now a case in the first test.
- After I clear a saved unsent message, the sidebar still offers Stash for the empty chat, which then stays out of the archive. I left it because the chat is empty.

A separate refactor pass had seven findings about names, comments and an unused default value. All are applied. A second review of the changes found one more case for the fallback, which is the condition on the linked tab.

A review of the finished branch found that archiving an unreadable chat threw away an image or a tagged file in its message box. That's the second commit. A look at that commit found the case with several chats, which is the third.

## Evidence

- Both new tests pass with the change and fail on the old sources. There the archive lists only the chat with messages, and no unreadable chat.
- With only the navigation list's file reverted, the test for unreadable chats fails because the chat stays in the archive.
- An existing test now archives an unreadable chat with text, an image and a tagged file. Without the second commit it fails for all three. Without the third it fails for text typed while the archive waits for another chat.
- The 18 test suites that use the changed code pass (384 tests), as do the lint and the app build.

I haven't run this in the debug app yet.
