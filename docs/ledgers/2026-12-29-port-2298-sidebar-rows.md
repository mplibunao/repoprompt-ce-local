# Chat row updates in the Agent Mode sidebar

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Redraw only changed rows and keep their state across reorders | Implemented | Sidebar port, part 1 | `perf(sidebar): skip unchanged chat rows and keep their state on reorder` |
| Keep commands on the original chat and refresh date headers and worktree badges | Implemented | Sidebar port, review | `fix(sidebar): keep pending commands tied to their original chat` |

## Scope

Upstream PR 2298 (`59c5e38e3`) removes paging. It relies on two earlier changes that RepoPrompt CE lacked. The approved first part of the port adapts those changes to the existing sidebar. It leaves paging, the "Show more" buttons, chat loading, and the archive rules in place. This distribution has no Overseers tab or matching sort and grouping controls.

## Decisions

Following upstream PR 1374 (`4d1ff6812`), the list compares the values each row displays and the IDs its commands use. It observes the workspace snapshot. Unrelated changes to the prompt no longer trigger an update to the list. Each list shares one set of actions. A Shift-click reads the order at the time of the click because SwiftUI can reuse a row after another chat moves past it.

Following upstream PR 1147 (`e0de86492`), the open list and the archive each identify rows by their own IDs. Previously, moving a chat to the top of a date section changed the identity of the whole section. Its rows could lose a press in progress.

A reorder should keep an unfinished rename, but a different chat can open in the same tab. The row now ties its editor and confirmation to the chat ID. Rename checks that ID before changing the title. Delete checks again after the app prepares to remove the tab. The lists share a date that updates when the calendar day changes. As in upstream PR 1374, the sidebar compares live worktree bindings and merge status even before the session index has an entry for the chat.

## Evidence

On build 89 with both changes, all 48 selected tests passed, including seven rendering tests. Formatting, strict lint and the RepoPrompt build passed. Each of the ten temporary regressions failed at the expected assertion.

- After a tab switched from chat A to B, A's rename left B alone. Switching during deletion kept B in the tab and set a warning in the sidebar state. Without those checks, B took A's title or disappeared from the workspace.
- Renaming one of 40 chats ran only that row's body. Disabling row equality ran all 40. An unrelated prompt edit didn't redraw the list or its rows. Observing every prompt change ran the list body once.
- The hosted list started in order A, B, C with A selected. Pinning B moved it above A without redrawing C. C's original Shift-click handler selected A and C. Skipping the list's order update or capturing the first order in that handler also selected B.
- A hosted row kept its view and a simulated press when its section's first chat changed and when it became first. Using the first chat's ID for the section lost both on each change.
- An idle chat moved from Today to Yesterday on the day change notification. Without the observer it stayed under Today. A live chat without an index entry gained a worktree label and a conflict badge. Omitting each input left its badge missing.

These checks didn't exercise a real click, sheet dismissal, the archive at midnight or a running app with 250 chats.
