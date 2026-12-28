# Keep the line endings that an edit doesn't change

Fixes #432

| Item | Outcome | Commit |
| --- | --- | --- |
| Each line keeps its own ending in a line-level edit | done | `fix(apply-edits): keep each line's own ending` |
| Lines added by an exact match end like the line they go into | done | same |
| New lines keep the file's ending after an edit removed every ending | done | `fix(apply-edits): keep line endings in two edge cases` |
| A rewrite of an empty file writes the text as given | done | same |

For the `edits` list, `apply_edits` replaces an exact match in place. If a search matches only after ignoring case or spacing, `DiffChunkTextApplier` replaces whole lines. Edits sent outside the list always go through `DiffChunkTextApplier`. It used to find the most common ending in the file and join every line with it. The final newline stayed only if it had that ending.

`DiffChunkTextApplier` now keeps a list with the ending of each line and applies every edit to that list too:

- A replaced line keeps the ending of the line it replaces. If an edit joins lines, the result ends like the last of them.
- If one line becomes several, the extra lines take its ending too.
- A line inserted between two others takes the ending of the line above, or of the line below at the top of the file. If the edit removed every ending, it takes the one that was most common in the file.
- The final newline stays if the last line had one, whatever its kind.

An exact match in the list put its replacement in as written, so LF text (Unix style) went into a CRLF file (Windows style). With only the first change, both examples in the issue would still end up with mixed endings. New lines from an exact match now take the ending of the line they go into. If the search itself contains a line break, the replacement goes in as written, so an edit can still change or remove an ending on purpose.

**Side effect:** an edit that removes every line now leaves an empty file. It used to leave one line break.

**An empty file** has no endings to keep. A rewrite of one lost the new text's final newline and turned CRLF into LF, already before this change. It now writes the text as given, like a rewrite that creates the file.

**Unchanged:** a rewrite, or an edit sent outside the `edits` list, keeps the file's own endings and its final newline, whatever the new text has. If it changes nothing but line endings, it fails with "diff generation produced no changes." I ran both kinds to confirm it.

If an edit removes the last line of a file without a final newline, the file still ends without one.

**Tests:** on the old code, `testEachLineKeepsItsOwnEnding` failed in six of its first seven cases and `testBatchKeepsLineEndingsThatNoEditChanges` in four of five. The cases that passed cover a last line without a newline and a final newline that an edit removes. Both already worked. On the first commit, the added case for a removed ending failed, and so did both cases of `testRewriteOfAnEmptyFileWritesTheTextAsGiven`. With both commits, the 45 tests of the diff and `apply_edits` suites pass, and so do lint and the build of all products.

A random test applied several edits to each of 240,000 small files with LF, CRLF, CR or mixed endings. It checked that every untouched line keeps its text and ending, and that no new kind of ending appears. It found 102 wrong results after the first commit and none after the second. In each one it printed, a new line had an ending that wasn't in the file before.

Upstream has the same code and no fix as of its commit `f9144ef72`.
