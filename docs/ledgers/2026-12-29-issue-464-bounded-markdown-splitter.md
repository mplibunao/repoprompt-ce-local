# Run ledger for #464, #465 and #466 · Streaming Markdown

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Bound the search and respect code fences | Implemented | Two builders | `fix(markdown): bound the search for a split in streaming replies` |
| 2. Cancel a skipped reveal | Implemented | Two builders | `fix(markdown): clear the pending reveal when the text reverts` |
| 3. Keep links intact and recheck the split on replacement | Implemented | Second builder | `fix(markdown): keep reference links intact and recheck the frozen text` |
| 4. Preserve paragraph breaks and check the entire reply on replacement | Implemented | Second builder | `fix(markdown): preserve paragraph breaks and refresh the split on replacement` |
| 5. Keep block spacing and reuse a checked split | Implemented | Second builder | `fix(markdown): keep block spacing and reuse the checked split` |
| 6. Measure the break once | Implemented | Second builder | `fix(markdown): count the line at a streaming split once` |
| 7. Keep a byte order mark inside the reply | Implemented | Second builder | `fix(markdown): skip splits before a byte order mark` |
| 8. Measure a reply at the width it was asked for | Implemented | Third builder | `fix(markdown): measure a reply at its new width` |
| 9. Keep the line after a table in place when the reply finishes | Implemented | Third builder | `fix(markdown): keep the line after a split table in place`, `test(markdown): check the total height of a split reply again` |

## 1. Search and fences

- #464 and #465 cover part of upstream PR 2049 (`925303a4e`). The old search counted both halves at each blank line. It also treated three backticks as the end of a four-backtick example.
- The resolver parses complete lines from the first 32 KiB once. It leaves blank lines inside code, tables and loose lists alone. Like upstream, it waits for a blank line after the second paragraph and skips the split if a bare carriage return makes line numbers unreliable.
- Upstream splits between paragraphs and can freeze several chunks. This app keeps one split. To find a break in replies with little prose, it also accepts some headings, lists and the ends of tables and fenced code blocks. It avoids breaks before tables and beside horizontal rules because they change the spacing.
- In separate debug test runs five hours apart, one search in an open code block took 367 ms before and 1.75 ms after at 40,000 characters. At 100,000 it took 2,685 ms and 1.13 ms. Neither version split the block. These figures predate the review changes.

## 2. Window reveal

- #466 is local. If a hidden edit reverts before the view displays it, the view cancels the queued compile and clears the pending reveal. The next visible edit used to send one extra scroll signal. The hosted test now sees zero signals for that edit and one when the view displays a later hidden edit.

## 3. Reference links and split limits

A definition at the end of a reply can resolve a link at the start. Like upstream PR 2049, the resolver scans the entire reply once for `]:`. It skips the split on any match, even inside a code example. The split leaves at least 8,000 UTF-8 bytes before it and 4,000 after it. The old search also required 120 lines in the tail. Now a reply with just a few long paragraphs can split.

## 4 and 5. Block spacing and changes to the tail

Upstream PR 2049 splits only between paragraphs. This port also accepts cuts before lists and after headings, closed fences and tables. The compiler now treats the tail as the next block when it adds space after the last top-level block. The test compares the joined text with the whole reply for each kind of block, including both table layouts.

The first replacement check compared the entire previous reply and saved it again on every append. The view now compares just the bytes the parser checked, at most 32 KiB. They include the start of the tail, so a fence inserted there forces a new search. On a match the view keeps the split without parsing again or updating the stored split. The check for link definitions still covers the entire reply.

## 6. Height at the split

With 13 pt text and a width of 640 pt, AppKit measured two paragraphs at 50 pt together. The separate views totaled 36 pt without the break and 68 pt with it. The stack adds 0 pt between them. The compiler now marks the final break of the frozen part. Its text view leaves the empty line after the break and the usual bottom margin to the tail.

## 7. Byte order mark

CommonMark skips U+FEFF at the start of a document. Cutting just before it can turn a literal line of tildes into a code fence. The resolver skips that cut and keeps any earlier valid split.

## 8. Height at a new width

In the live round of build 90, a finished reply of 22,000 characters lost 108 pt of its height after the window was minimized and shown again. The next message covered its last six lines.

SwiftUI asks the text view for its height at a new width before it changes the view's frame. The view sets that width on its text container, and AppKit answers by calling `setFrameSize` with the current frame. The view's own override then put the old width back. The view laid the text out at the old width and stored that height for the new one. A scroller that appears beside the chat changes the width by 16 or 17 pt, and that's enough. With 16 pt text the reply needs 3,872 pt at a width of 1,017 pt and 3,980 pt at 1,000 pt.

This isn't part of the split. A finished reply is one view, and build 89 has the same code. It's fixed here because nobody can read the covered lines, and the fix is a flag that skips the override during a measurement. Upstream PR 2043 (`8f17b4ae3`) added the same flag. The new test places a view at 640 pt and asks for its height at 320 and 900 pt. Each must equal the height of a view that was never placed.

## 9. First line after the split

When a table ended the frozen part, the line after it moved up by 2.5 pt as the reply finished. The frozen view rounded its height up and added 2 pt of the margin that a view with a table gets. The whole reply adds both at its end. The frozen view now reports the exact position of the bottom of its last line. The spacing test compares that height with where the next line starts in the whole reply, at widths of 640 and 320 pt. It also compares the total heights and allows only the differences listed under Limits.

## Limits

The line after a split keeps its place when the reply finishes, but the height of the whole reply can change. Below, a native table is one that AppKit draws, with at most 300 rows and 50,000 characters.

- **Native table only above the split:** the finished reply is taller, by less than 3 pt. The tail's view can't see the table and adds 2 pt less margin than the finished reply. Rounding can add almost 1 pt. With Latin text the difference is 2.5 pt, or 1.5 pt if the reply starts with the table.
- **Native tables on both sides:** the finished reply is less than 1.5 pt shorter or less than 1 pt taller. With Latin text it's 0.5 pt shorter.
- **No native table above the split:** the difference is less than 1 pt either way. With Latin text there is none.

The bounds follow from the rounding. The larger differences need text whose lines have fractional heights, such as Arabic, Thai, Tibetan or Khmer. No text is cut off, and a reader who follows the end sees the reply move by the difference once.

A first block longer than 32 KiB never splits, even after it closes. If the second paragraph has no following blank line within that window, the resolver also skips the break before it. With no other break the app compiles the whole reply again on each update it displays.

In separate runs of a debug test build five hours apart, we also measured a fresh search in a 100,000-character reply with headings, tables and code. The old search left 4,211 characters to compile and the new one left 67,332. Median compile time for that part rose from 3.84 ms to 70.77 ms. This can happen when you return to a tab and the row first appears late in a stream. A row visible from the start can keep an earlier split. Completed replies use immediate rendering without a split.

## Checks

The initial debug run passed 40 tests across `MarkdownPresentationUpdateTests`, `EnhancedMarkdownBareURLTests` and `AgentTranscriptRowBoundaryTests`, plus formatting, lint, guardrails and the RepoPrompt build. The fence, block and reveal tests failed against `ef8b04ac3`. Review replaced the extra hosted growth check with a regression test for an emoji at the search limit. The hosted tests measure installed text and signals. I didn't check scrolling in the app.

After items 8 and 9, the same three suites passed with 44 tests, and formatting, lint and the RepoPrompt build passed. Without the flag of item 8, the new test failed at both widths. With the old rounding and margin of item 9, the spacing test failed in all three cases that have a native table above the split. With a table margin 4 pt larger, or with heights rounded up to multiples of 4 pt, the next line stayed in place and only the comparison of the total heights failed. A temporary sweep compiled 784 splits in seven scripts at 13, 14, 16 and 18 pt. The next line was in place in all of them. The finished reply was 0.81 to 2.83 pt taller with a native table only above the split. With native tables on both sides it was between 1.39 pt shorter and 0.89 pt taller, and without one above the split between 0.89 pt shorter and 0.80 pt taller. An off-screen window with the text view, its SwiftUI wrapper and the 22,000-character reply showed the 108 pt loss on build 89's code and no loss with the flag. That window didn't change its width when it was minimized, so the live round has to repeat the minimize step in the app.
