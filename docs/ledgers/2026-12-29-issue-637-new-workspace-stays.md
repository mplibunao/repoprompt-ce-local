# Run ledger: A new workspace stays while it's being created

Request: #637 and #686 · Plan: none, the request approved a short plan

A new workspace dropped out of the window's list when another change arrived before its first save was done.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| 1. Keep a new workspace in the list | done | none, written by the orchestrator; pair, one for the review and one for the refactor pass | `fix(workspace): keep a new workspace while it's being created` |
| 2. Make the test of the refused switch independent of timing | done | none, written by the orchestrator | `test(workspace): wait for the git data folder before a refused switch` |

## 1. Keep a new workspace in the list

- Decision: the window remembers a new workspace from its creation until the creation task has ended, and `applyDomainWorkspaceProjection` keeps it in the list. All three ways a list arrives from the runtime go through that function. Source: request.
- Decision: the list has a workspace only once if it becomes a temporary one during its creation. Source: review finding.
- Decision: a bulk delete during the creation reports the workspace as already absent, but it remains in the list and can be deleted again. The creation takes only milliseconds, so there's no code for it. Source: review finding, declined.
- Decision: a workspace whose creation failed leaves the list with the next change, as before. The user may already be typing in it. Source: request.
- Evidence: the new test fails without the rule, and passes with it. In one run of the issue's 40 pairs of creations, one pair lost a workspace without the rule and none with it. 101 tests passed in the six suites closest to it, along with lint and the `RepoPrompt` build.
- Deferred: the live check in the debug app.

## 2. Make the test of the refused switch independent of timing

- Decision: `testASwitchStopsWhenNothingCanKeepTheEdits` waits for the load of the app's own folder before it records the window's folders. Source: #686.
- Evidence: the test passed 100 times in a row.
