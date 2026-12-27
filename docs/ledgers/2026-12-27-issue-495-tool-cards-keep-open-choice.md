# Keep a tool card open or closed the way I left it

I'm porting the disclosure part of upstream PR 1762 (`f43fd5946` and `12ae8391f`) for #495. A tool card doesn't stay the way I left it, for two reasons. A Bash card I opened closes when its command finishes, because the new result makes SwiftUI build the card again. And some cards open or close themselves when their result changes: a prompt export card I closed can reopen without being built again.

| Item | Outcome | Commit |
| --- | --- | --- |
| 1. Remember the choice, with the Bash and `apply_edits` cards | done | Keep a tool card open or closed when its result changes |
| 2. The other 25 cards and the long assistant reply | done | Keep every tool card and long reply open or closed the way I left it |

## 1. Remember the choice

The transcript store now keeps each choice in memory, by tab and transcript item. A press on the header records it. A card that opens or closes itself doesn't record anything, and it can't change a choice I made. Closing a tab, switching workspaces, Clear Chat, and opening another saved chat in the tab each forget that tab's choices. Deleting a chat removes its session before its tab closes, and a press in between would leave a choice behind, so I clear the choices again when the tab is gone.

I left two parts of upstream's key out. The workspace ID can be wrong for a moment during a workspace switch, and a card would lose its choice then. The control name would separate Context Builder's running card from its finished card, so a running card I opened would close at the end.

I ported both commits because `f43fd5946` alone lets a card overwrite my choice when it opens itself, and never forgets a choice.

The card reads its own state before the remembered choice. Upstream reads them the other way round, and then the first press on a rebuilt card did nothing in my test. I had also planned a second read when the card hands its binding on. No test failed without it, so I left it out.

On `41d56e8e8`, a debug build closed an opened Bash card after a chat switch, after closing another chat, and when the card moved into a group.

`AgentTranscriptRowBoundaryTests` has four new tests. Each one failed when I broke what it protects:

- `testToolCardKeepsItsTabsChoiceWhenItsResultIsReplaced` failed with the Bash card back on `@State`: the card ignored the remembered choice, both while its command ran and after it finished. Without the render revision as the card's identity, it timed out waiting until "the newest edit card opens itself for a diff", which shows that the test covers a rebuilt card. With a key that ignores the tab, another tab's cards started with this tab's choices.
- `testPressAfterRebuildRedrawsOnlyItsCard` timed out waiting until "the first press after the rebuild closes the card", both with a plain Boolean as the local state and with upstream's read order. A wrapper that observed the store redrew an unchanged neighbor card. A record marked `@Published` published the store on each press. With a key that ignores the item, the press stored its choice for the neighbor too.
- `testAutomaticChangeDoesNotReplaceAChoice` reported "a changed input must not replace the choice" when a card's own change was recorded like a press, which is how `f43fd5946` behaves.
- `testRemovingATabForgetsOnlyItsChoices` lost the other tab's choice when removing one tab cleared the whole record.

The tests can't press a real header, because SwiftUI doesn't deliver mouse events to a window that's never shown. They record a choice through the store or the card's binding. No test covers the separate line that rebuilds Context Builder's finished card.

## 2. The other cards and the long reply

I moved the remaining 25 cards and the long assistant reply from `@State` to the same wrapper. Only their declarations changed, three `init` lines, and the two writes behind "Show more lines" and "Show less". Those two come from a press, so they go through the binding and are remembered.

I read each card for three things. No other direct write comes from a press. No row shows two controls that share a choice. The Context Builder, prompt, and edit cards still open and close themselves until I press them.

A Context Builder card I close while it runs now stays closed when the run goes on to write a plan or asks a question. I accept that, as upstream does. One press brings back its content.

I added no test here, because the four tests cover the wrapper and the other cards add no rule of their own. All 14 tests in `AgentTranscriptRowBoundaryTests` passed, and the app built.

`ToolResultContentView` and `DiffContentView` stay on `@State`. Nothing shows them.
