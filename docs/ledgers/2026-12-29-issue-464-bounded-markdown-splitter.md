# Run ledger for #464, #465 and #466 · Streaming Markdown

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Bound the search and respect code fences | Implemented | Two builders | `fix(markdown): bound the search for a split in streaming replies` |
| 2. Cancel a skipped reveal | Implemented | Two builders | `fix(markdown): clear the pending reveal when the text reverts` |

## 1. Search and fences

- #464 and #465 cover part of upstream PR 2049 (`925303a4e`). The old search counted both halves at each blank line. It also treated three backticks as the end of a four-backtick example.
- The resolver parses complete lines from the first 32 KiB once. It looks between top-level blocks, so blank lines inside code, tables and loose lists stay inside them. A paragraph at the end can still turn into a heading or table. The resolver waits for a blank line after it.
- This app keeps one split. The mounted view stores the first UTF-16 offset in SwiftUI state. In a hosted view the split stayed in place as text arrived with the window visible and hidden and when the window reappeared, even when a fresh search chose a later break. That check also passed before the change.
- A spacing probe found a larger gap after a horizontal rule and less space before a table. The resolver avoids those cuts and keeps a code block's top border away from the start of the second view.
- In separate debug runs, one search in an open code block took 367 ms before and 1.75 ms after at 40,000 characters. At 100,000 it took 2,685 ms and 1.13 ms. Neither version split the block. A mixed reply can leave more text to compile after the split. These timings cover the search alone.

## 2. Window reveal

- #466 is local. If a hidden edit reverts before the view displays it, the view cancels the queued compile and clears the pending reveal. The next visible edit used to send one extra scroll signal. The hosted test now sees zero signals for that edit and one when the view displays a later hidden edit.

## Checks

The initial debug run passed 40 tests across `MarkdownPresentationUpdateTests`, `EnhancedMarkdownBareURLTests` and `AgentTranscriptRowBoundaryTests`, plus formatting, lint, guardrails and the RepoPrompt build. The fence, block and reveal tests failed against `ef8b04ac3`. Review replaced the extra hosted growth check with a regression test for an emoji at the search limit. The hosted tests measure installed text and signals. I didn't check scrolling in the app.
