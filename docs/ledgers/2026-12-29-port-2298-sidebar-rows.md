# Chat row updates in the Agent Mode sidebar

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Redraw only changed rows and keep their state across reorders | Implemented | Sidebar port, part 1 | `perf(sidebar): skip unchanged chat rows and keep their state on reorder` |
| Keep commands on the original chat and refresh date headers and worktree badges | Implemented | Sidebar port, review | `fix(sidebar): keep pending commands tied to their original chat` |
| Keep selected chats and related tabs tied to their original IDs | Implemented | Sidebar port, selection review | `fix(sidebar): check selected and related chats before removal` |
| Stop removal when a related chat is open in another tab or a new archived child appears | Implemented | Sidebar port, archive review | `fix(sidebar): recheck related chats before deleting a parent` |
| Check indexed chats on selected rows and allow explicit copies | Implemented | Sidebar port, ownership review | `fix(sidebar): distinguish indexed chats from explicit copies` |
| Refresh a tab's row after a link opens another chat in it | Implemented | Sidebar port, debug-app check | `fix(sidebar): refresh a tab's row after a link changes its chat` |

## Scope

Upstream PR 2298 (`59c5e38e3`) removes paging. It relies on two earlier changes that RepoPrompt CE lacked. The approved first part of the port adapts those changes to the existing sidebar. It leaves paging, the "Show more" buttons, chat loading, and the archive rules in place. This distribution has no Overseers tab or matching sort and grouping controls.

## Decisions

Following upstream PR 1374 (`4d1ff6812`), the list compares the values each row displays and the IDs its commands use. It observes the workspace snapshot. Unrelated changes to the prompt no longer trigger an update to the list. Each list shares one set of actions. A Shift-click reads the order at the time of the click because SwiftUI can reuse a row after another chat moves past it.

Following upstream PR 1147 (`e0de86492`), the open list and the archive each identify rows by their own IDs. Previously, moving a chat to the top of a date section changed the identity of the whole section. Its rows could lose a press in progress.

A reorder should keep an unfinished rename, but a different chat can open in the same tab. The row now ties its editor and confirmation to the chat ID. Rename checks that ID before changing the title. Delete checks again after the app prepares to remove the tab. The lists share a date that updates when the calendar day changes. As in upstream PR 1374, the sidebar compares live worktree bindings and merge status even before the session index has an entry for the chat.

When a user selects several rows, the sidebar records each chat ID at selection time, including tabs that have yet to get one. A replacement clears the selection and closes the confirmation when the list refreshes. Delete and Archive check the remaining rows after waits. They also check which chat led the app to include each child tab. An older child can share a tab with an unrelated chat, so comparing tab IDs alone could remove both.

A link can open another chat in a tab. Until this port, the row changed only if loading the chat changed the session index or its dates. Opening an earlier chat again often changes neither, so the row kept the ID of the chat it replaced. The link now refreshes the sidebar when it ends, whether or not it opened the chat.

The sidebar consults the indexed merge badge only when the live chat has no merge operations. A completed operation suppresses an old conflict from the index.

### Which tab can Delete or Archive remove?

The sidebar checks each pending row before removal. A live chat ID takes precedence over a stored ID. Either counts as an explicit link. The table traces the rule by reading the code. The other tab has an explicit link to the same chat. “Pass” means this row passes the ownership check. Any other pending row can still stop the action. Only Delete removes archived rows.

| Pending row | Tab | Chat ID source | Other tab | Ownership check |
| --- | --- | --- | --- | --- |
| Selected | Open | Explicit | Open | Pass |
| Selected | Open | Explicit | Archived | Pass |
| Selected | Open | Index only | Open | Refuse |
| Selected | Open | Index only | Archived | Refuse |
| Selected | Archived | Explicit | Open | Pass |
| Selected | Archived | Explicit | Archived | Pass |
| Selected | Archived | Index only | Open | Refuse |
| Selected | Archived | Index only | Archived | Refuse |
| Added by the plan | Open | Explicit | Open | Pass |
| Added by the plan | Open | Explicit | Archived | Pass |
| Added by the plan | Open | Index only | Open | Refuse |
| Added by the plan | Open | Index only | Archived | Refuse |
| Added by the plan | Archived | Explicit | Open | Pass |
| Added by the plan | Archived | Explicit | Archived | Pass |
| Added by the plan | Archived | Index only | Open | Refuse |
| Added by the plan | Archived | Index only | Archived | Refuse |

If neither tab has an explicit link, the index alone can't settle which tab belongs to the chat. Deletion by chat ID and Clear remain under #734.

## Evidence

With the refresh after a link, 211 tests passed in eight sidebar, chat loading and link suites. Formatting, strict lint and the RepoPrompt build passed.

- In the debug app, before this fix, Rename was open on chat A's row when a link opened chat B in the same tab. The sheet didn't close, and pressing Rename changed B's title. Build 89's code has the same link route and a Rename without a chat check, so the fault isn't new.
- A temporary test repeated those steps with the real list and rename sheet in an off-screen window. Without the refresh, the row still held B's ID while the tab showed A, and Rename gave B the title typed for A. With the refresh, the row held A's ID, the link to B closed the sheet, and both chats kept their titles.
- The same temporary test ran with the refresh but without the chat ID as the row's view identity. The sheet didn't close and Rename changed B's title, so closing the sheet needs both.
- The committed test follows a link to another chat and a link back, and checks the ID in the row after each. Without the refresh it fails after the link back. It doesn't open the sheet.

The debug app hasn't run with this fix yet. The temporary test didn't open the Delete confirmation.

On the build 89 base, 62 tests passed, including 18 rendering tests and five archive tests. Formatting, strict lint and the RepoPrompt build passed.

- At `f54a3acbd`, deleting an archived row linked only by the index also closed the open tab with that chat. The sidebar now warns and keeps both rows.
- At the same commit, Delete refused to remove two archived copies with the same stored chat ID. It now removes both without a warning.

A refused bulk Pin or Unpin now reloads the list through the same branch as Delete and Archive. The reload test exercises Delete.

At `f54a3acbd`, 60 tests passed, including 16 rendering tests and five archive tests. Formatting, strict lint and the RepoPrompt build passed. All 16 rendering tests passed with the temporary switches off. Each of the five regressions failed at the expected assertion.

- A new archived child appeared during preflight. Without the final check for archived children, Delete removed the parent alone.
- The index placed chat A in a tab showing B, while another tab explicitly owned A. Without the ownership check, deleting A removed both tabs.
- Replacing a selected archived chat stopped the whole Delete before preflight and refreshed the archive. Without the ID check, Delete started preflight. Skipping the reload left the old chat on screen. In a hosted list, clearing a stale selection preserved a partial result. Without the notice check, the list reported that nothing changed.

At `4f093407d`, 57 tests passed, including 13 rendering tests and five archive tests. Formatting, strict lint and the RepoPrompt build passed. All 13 rendering tests also passed with the temporary switches off. Each of the 12 switches then failed its intended assertion.

- Switching a selected chat before confirmation or during preflight stopped Delete. Delete also stopped when a blank tab got its first chat. Taking IDs at confirmation, ignoring a blank tab or skipping the second check let Delete proceed. Keeping a stale selection left it visible after a refresh.
- Delete and Archive left an unrelated chat in a child tab alone. Without the child ID checks, each action removed the tab from the open list.
- Clicking an outdated row opened its tab. Blocking the click handler ignored the click. Blocking activation left another tab active. A stale Rename refreshed the list and warned. Disabling either step lost that result. Skipping the Restore check took the replacement out of the archive. Ignoring a completed live merge left a conflict badge on screen.

At `b5b66f508`, all 48 selected tests passed, including seven rendering tests. Formatting, strict lint and the RepoPrompt build passed. Each of the ten temporary regressions failed at the expected assertion.

- After a tab switched from chat A to B, A's rename left B alone. Switching during deletion kept B in the tab and set a warning in the sidebar state. Without those checks, B took A's title or disappeared from the workspace.
- By the time the new title appeared, the test recorded one distinct row ID out of 40. Disabling row equality produced 40 IDs. The list and its rows didn't redraw before the parent view applied an unrelated prompt edit. Observing every prompt change ran the list body once.
- The hosted list started in order A, B, C with A selected. Pinning B moved it above A without redrawing C. C's original Shift-click handler selected A and C. Skipping the list's order update or capturing the first order in that handler also selected B.
- A hosted row kept its view and a simulated press when its section's first chat changed and when it became first. Using the first chat's ID for the section lost both on each change.
- An idle chat moved from Today to Yesterday on the day change notification. With the day update disabled, it stayed under Today. A live chat without an index entry gained a worktree label and a conflict badge. Omitting each input left its badge missing.

The day test covers only the open list. No test exercises the archive at midnight. Real clicks, sheet dismissal and a running app with 250 chats still need a live check.

## Limits

Bulk Delete checks the original IDs of selected archived chats. Clear builds its targets at confirmation and checks only the archive and tab IDs of those targets. It includes chats beyond the visible page, even when the archive is collapsed. Protecting Clear would require capturing that full set when the confirmation opens. Issue #734 covers Clear, deletion by tab ID and the warning for related chats. Confirming Delete on a tab can erase more than one saved chat. The tests check the workspace tabs and sidebar state only.

If a sub-agent's tab contains two chats of the same parent and has no stored chat ID, the sidebar refuses to delete the parent. Deleting the sub-agent's row first lets the user delete the parent.

On an unlinked tab, the list excludes a chat already open in another tab, but the command check can still pick it from the index and refuse the command. Changing only that check could let Rename write the title to the other chat because Rename looks up the chat ID again.
