# Keep JSON text in tool arguments

| Item | Outcome | Agent session | Commit |
| --- | --- | --- | --- |
| #729 | The app and headless server keep JSON strings in edits. | Builder | `fix(mcp): preserve JSON text in tool arguments` |
| #729 | `agent_run` reads an encoded `response` the same way as before. | Second builder, after two reviews | `fix(mcp): read an encoded agent_run response as before` |

## Decisions

- Issue #729 calls for the same edit with plain and wrapped arguments. Both servers pass `apply_edits` through `MCPToolArgsNormalizer` before checking the edit mode. The fix belongs there.
- The normalizer could decode a single JSON string as the whole request. It could also decode a string beside other arguments as an object or array. Both steps now leave strings alone when the tool schema declares a string. The schema distinguishes file text in `file_actions.content` from the object in `agent_run.content`. This was the builder's choice.
- The edit builder also accepts `with` and `content` as replacement text. The normalizer uses the same keys it checks when repairing a replacement. An object or array sent in place of a rewrite string has already lost its original formatting. The edit builder still counts only modes of the right type.

## Evidence

`ApplyEditsNoChangeTests` compares the bytes sent to the write host for a formatted JSON rewrite and for replacements of `{}` with `[]`. It also checks the error for a rewrite and a replacement in one call. `DirectHeadlessCompositionTests` checks that the headless server classifies a rewrite of `[]` as a rewrite. `MCPDomainStandaloneCompositionTests` checks a search pattern sent alone, prompt text, file contents, and a structured argument. It also checks that `agent_run` reads an encoded `response` the same way as before.
