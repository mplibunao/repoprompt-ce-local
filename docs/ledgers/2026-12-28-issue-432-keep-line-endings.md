# Keep the line endings that an edit doesn't change

Fixes #432

| Item | Outcome | Commit |
| --- | --- | --- |
| Each line keeps its own ending in a line-level edit | done | `fix(apply-edits): keep each line's own ending` |
| Lines added by an exact match end like the line they go into | done | same |

For the `edits` list, `apply_edits` replaces an exact match in place. If a search matches only after ignoring case or spacing, `DiffChunkTextApplier` replaces whole lines. Edits sent outside the list always go through `DiffChunkTextApplier`. It used to find the most common ending in the file and join every line with it. The final newline stayed only if it had that ending.

`DiffChunkTextApplier` now keeps a list with the ending of each line and applies every edit to that list too:

- A replaced line keeps the ending of the line it replaces. If an edit joins lines, the result ends like the last of them.
- A new line takes the ending of the line above, or of the line below at the top of the file.
- The final newline stays if the last line had one, whatever its kind.

An exact match in the list put its replacement in as written, so LF text (Unix style) went into a CRLF file (Windows style). With only the first change, both examples in the issue would still end up with mixed endings. New lines from an exact match now take the ending of the line they go into. If the search itself contains a line break, the replacement goes in as written, so an edit can still change or remove an ending on purpose.

**Side effect:** an edit that removes every line now leaves an empty file. It used to leave one line break.

**Unchanged:** a rewrite and an edit sent outside the `edits` list still keep the file's final newline when the new text lacks it. If such an edit changes only line endings, it still fails with "diff generation produced no changes." I read both in the code and didn't run them.

**Tests:** on the old code, `testEachLineKeepsItsOwnEnding` failed in six of its seven cases and `testBatchKeepsLineEndingsThatNoEditChanges` in four of five. The cases that passed cover a last line without a newline and a final newline that an edit removes. Both already worked. With the change, the 44 tests of the diff and `apply_edits` suites pass, and so do lint and the build of all products.

Upstream has the same code and no fix as of its commit `f9144ef72`.
