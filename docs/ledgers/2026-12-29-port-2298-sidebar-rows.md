# Chat row updates in the Agent Mode sidebar

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| Redraw only changed rows and keep their state across reorders | Implemented | Sidebar port, part 1 | `perf(sidebar): skip unchanged chat rows and keep their state on reorder` |

## Scope

Upstream PR 2298 (`59c5e38e3`) removes paging. It relies on two earlier changes that RepoPrompt CE lacked. The approved first part of the port adapts those changes to the existing sidebar. It leaves paging, the "Show more" buttons, chat loading, and the archive rules in place. This distribution has no Overseers tab or matching sort and grouping controls.

## Decisions

Following upstream PR 1374 (`4d1ff6812`), the list compares the values each row displays and the IDs its commands use. It observes the workspace snapshot. Unrelated changes to the prompt no longer trigger an update to the list. Each list shares one set of actions. A Shift-click reads the order at the time of the click because SwiftUI can reuse a row after another chat moves past it.

Following upstream PR 1147 (`e0de86492`), the open list and the archive each identify rows by their own IDs. Previously, moving a chat to the top of a date section changed the identity of the whole section. Its rows could lose a press in progress.

## Evidence

On build 88 with the changes, 44 tests passed, including three new rendering tests. Formatting, strict lint, and the RepoPrompt build passed. Each temporary change below caused the expected assertion to fail.

- Renaming one of 40 chats ran only that row's body. Disabling row equality ran all 40. Typing in the prompt didn't redraw the list or its rows. Observing every prompt change ran the list body once.
- With A as the anchor, the order changed from A, B, C to A, C, B. The gesture handler created for C before the move selected only A and C. Freezing the list order or capturing it in the handler also selected B.
- A hosted row kept its view and a simulated press when its section's first chat changed and when it became first. Using the first chat's ID for the section lost both on each change.

These checks didn't deliver a mouse click or measure a running app with 250 chats.
