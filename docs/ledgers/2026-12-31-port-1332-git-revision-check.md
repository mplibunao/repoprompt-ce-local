# Run ledger: Port upstream PR 1332, check a Git revision before it reaches Git

Request: none · Plan: `port-1332-git-revision-check-2026-12-31.md`

Make the `git` tool of the app and of the headless server (`repoprompt-mcp --backend headless`) check a caller's revision before it reaches Git, as upstream does. Below, "app show" and "headless show" are the tool's `show` operation in each of the two, and `diff` is its `diff` operation in the app. The headless `diff` takes no revision.

Base: `main` at `e0868117b`. The work began on `5240655f0` and moved before the commit.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Port the check to the `git` tool | done | engineer · Orchestrate 1/1: gitref, check a Git revision | `fix(git): check a revision before it reaches Git` |

## 1. Port the check to the `git` tool

### Decisions

- Decision: the port takes upstream commit `f4fae985e` line by line. The check is in `Sources/RepoPromptShared/MCP/GitRevisionArgument.swift`. Upstream's list of `GitService` functions calls it, and so do the app's tool provider and the headless `inspectGit`. The argument lists of `getRefSHA`, `runDiff` and `commitInfo` change as in upstream. Three of the `GitService` functions have no caller here. They get the check too, which keeps later ports comparable. Source: approved plan.
- Decision: `InvalidRevision` has a `description` with the same sentence as `errorDescription`. The headless server shows errors with `String(describing:)`, which would print the type's name. Upstream changed that rendering in upstream PR 1182, which isn't ported. Source: approved plan.
- Decision: `commitInfo` also passes `--no-show-signature`, which `f4fae985e` doesn't. With `log.showSignature` on, Git prints a report before the ID of a signed commit. The app's show builds its diff from that ID since this change, so it would refuse a signed commit that it showed before. Upstream turns the setting off in upstream PR 1336, which isn't ported. Source: refactor review.
- Decision: app show of a range such as `A..B` answers with the newest commit, and its message also contains the records of the others. It failed before. Upstream answers the same way. Source: orchestrator judgment, to stay with upstream.
- Decision: `runDiff` keeps its separate branch for a diff without paths, although it now does the same as the next one, and the compare operand is still read in two places. Upstream has both. Source: orchestrator judgment, after the refactor review suggested to merge them.
- Decision: the tests cover upstream's cases. Upstream's headless test became two, which call the installed tool through the suite's own helpers: one refuses an invalid `ref`, and one reads valid revisions from a repository that has a file named `HEAD`. This port adds a test that resolving a revision needs exactly one, and a test that commit metadata doesn't depend on the signature setting. Source: approved plan, and the refactor review for the last one.
- Decision: on the new base, the `show` case of the headless `inspectGit` holds the check itself. Since #730 its `switch` runs before the workspace is read, so an invalid `ref` is refused without a bound workspace, as upstream does. The suite's helper always binds one, so no unit test covers that order. The run of the headless server below does. Source: approved plan.

### Refused values and replacements

These calls went through before and are refused now. Upstream refuses the same ones.

| Refused now | Send instead |
| --- | --- |
| `diff` with a range as the base, such as `uncommitted:A..B` | The range alone, `A..B` |
| `diff` with a file or folder as `compare` | `path` or `paths` |
| Headless show with a file or folder as `ref` | A revision such as `HEAD`, or `HEAD:README.md` for the file's text |
| App show with `:/text` | `HEAD^{/text}` |
| A name with an invisible control or format character | The commit's ID |
| A value that starts with a dash | A revision |

### Evidence

All runs are on the base above, through the shared build queue.

- `GitRevisionArgumentTests`, `DirectHeadlessCompositionTests`, `GitServiceSplitUnifiedDiffByFileRecoveryTests` and `GitStatusActorWorktreeListingTests`: 39 tests, 0 failures. The change adds eight of them.
- With the base's three source files, the first two suites ran 28 tests and seven failed, all of them new. The eighth new test covers only the new file, so it passes there too.
- Format, lint and guardrails had no findings, and `repoprompt-mcp` and `RepoPrompt` build.
- A headless server built from the base and one built from the change got the same 18 calls over stdio, in a throwaway repository and an isolated profile. An invalid `ref` gets the sentence, also without a bound workspace. A branch that has the same name as a folder gave Git's "both revision and filename" error before, and its commit now. For a revision that doesn't exist, Git's error reads `bad revision` now. `HEAD`, `HEAD~1`, a tag, a range, `HEAD:README.md`, an absent `ref`, `status`, `log`, `diff` and `blame` reply as before.

### Reviews

- The review of the change ended after three rounds with no open finding in the source. Its first round led to stricter assertions in the tag test and in the headless test of valid revisions.
- The refactor review found the signature case, which is fixed, and suggested two merges of code, which the decisions above decline. Its follow-up had no findings.
- The follow-up on the new base found the headless `show` case correct and had no source finding.
- Not changed: the tests that read a commit message still see a person's own Git configuration, through `XDG_CONFIG_HOME` or a `format.pretty` that leaves the message out. The shared fixture doesn't shield them from it.

### Not shown

- Nobody ran the change on a Jujutsu repository. The provider checks the value before the app chooses between Git and Jujutsu.
- No unit test covers the provider's three lines, as upstream has none.
- At the time of the commit, nobody had run the change in the debug app.
