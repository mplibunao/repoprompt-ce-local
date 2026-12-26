# Wait for long Oracle answers in the CLI

The 300-second timeout in `rpce-cli` could cost me a second Oracle call to get the answer or its export path (#535).

| Item | Outcome | Commit |
| --- | --- | --- |
| Remove the default deadline for `oracle_send` | done | `fix(cli): wait for oracle_send replies past five minutes by default` |

I ported the timeout policy and resolver test from upstream PR 1341 (`35cb31906`). I kept the change in the CLI because the app can still save the reply after the client times out. I also corrected `--help-scripting` so callers know when to set their own limit. A stalled provider can leave the CLI waiting indefinitely.

I ran the new test before changing the policy. Only the default failed, with `300.0` seconds. After the change, the resolver returned `nil` by default and with the timer disabled. It honored the explicit 90-second limit. All 27 tests in `MCPExportWatchdogContractTests` passed, including the checks for ordinary exports. Formatting, lint and the `repoprompt-mcp` build passed. I checked the rebuilt CLI's help.

I still need to verify on the candidate that the terminal receives both the answer and the path to a matching export after 300 seconds (#535).
