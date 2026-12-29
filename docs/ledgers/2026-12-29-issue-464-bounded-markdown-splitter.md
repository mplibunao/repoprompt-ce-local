# Run ledger for #464, #465 and #466 · Streaming Markdown

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Bound the search and respect code fences | Implemented | Two builders | `fix(markdown): bound the search for a split in streaming replies` |
| 2. Cancel a skipped reveal | Implemented | Two builders | `fix(markdown): clear the pending reveal when the text reverts` |
| 3. Keep links intact and recheck the split on replacement | Implemented | Second builder | `fix(markdown): keep reference links intact and recheck the frozen text` |

## 1. Search and fences

- #464 and #465 cover part of upstream PR 2049 (`925303a4e`). The old search counted both halves at each blank line. It also treated three backticks as the end of a four-backtick example.
- The resolver parses complete lines from the first 32 KiB once. It leaves blank lines inside code, tables and loose lists alone. Like upstream, it waits for a blank line after the second paragraph and skips the split if a bare carriage return makes line numbers unreliable.
- Upstream splits between paragraphs and can freeze several chunks. This app keeps one split. To find a break in replies with little prose, it also accepts some headings, lists and the ends of tables and fenced code blocks. It avoids breaks before tables and beside horizontal rules because they change the spacing.
- In separate debug test runs five hours apart, one search in an open code block took 367 ms before and 1.75 ms after at 40,000 characters. At 100,000 it took 2,685 ms and 1.13 ms. Neither version split the block. These figures predate the review changes.

## 2. Window reveal

- #466 is local. If a hidden edit reverts before the view displays it, the view cancels the queued compile and clears the pending reveal. The next visible edit used to send one extra scroll signal. The hosted test now sees zero signals for that edit and one when the view displays a later hidden edit.

## 3. Reference links and replacements

A definition at the end of a reply can resolve a link at the start. Like upstream PR 2049, the resolver scans the entire reply once for `]:`. It skips the split on any match, even inside a code example. The view reuses a split only if the frozen bytes still match and at least 4,000 bytes remain. Otherwise it uses the new search result. The hosted replacement test checks that the split no longer moves as more text arrives in the visible window.

## Limits

A first block longer than 32 KiB never splits, even after it closes. If the second paragraph has no following blank line within that window, the resolver also skips the break before it. With no other break the app compiles the whole reply again on each update it displays.

In separate runs of a debug test build five hours apart, we also measured a fresh search in a 100,000-character reply with headings, tables and code. The old search left 4,211 characters to compile and the new one left 67,332. Median compile time for that part rose from 3.84 ms to 70.77 ms. This can happen when you return to a tab and the row first appears late in a stream. A row visible from the start can keep an earlier split. Completed replies use immediate rendering without a split.

## Checks

The initial debug run passed 40 tests across `MarkdownPresentationUpdateTests`, `EnhancedMarkdownBareURLTests` and `AgentTranscriptRowBoundaryTests`, plus formatting, lint, guardrails and the RepoPrompt build. The fence, block and reveal tests failed against `ef8b04ac3`. Review replaced the extra hosted growth check with a regression test for an emoji at the search limit. The hosted tests measure installed text and signals. I didn't check scrolling in the app.
