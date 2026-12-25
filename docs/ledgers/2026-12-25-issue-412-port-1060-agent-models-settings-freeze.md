# Run ledger: port upstream PR 1060, Agent Models settings freeze

Request: issue #412 · Plan: `port-1060-agent-models-settings-freeze-2026-12-25.md`

Opening Settings → Agent Models could freeze the app. Resolving the four sub-agent roles (Explore, Engineer, Pair, and Design) rebuilt and sorted the Codex model list again and again on the main thread. The run adapts the cache from upstream PR 1060, passes one set of records through each list build as upstream PR 1590 does, and corrects a cyclic sort that upstream PR 813 had fixed. A record is one model as Codex reports it, and an option is one row in a model menu: a model at one reasoning effort.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Time the list build before the port | done | orchestrator | none |
| 2. Build each list from one set of records | done | engineer (Claude Sonnet 5.5) | `fix(models): build each Codex model list from one set of records` |
| 3. Keep finished lists in the registry | done | engineer (Claude Sonnet 5.5) | `perf(models): reuse finished Codex model lists` |
| 4. Give the Codex option sort one consistent order | done | engineer (Claude Sonnet 5.5) | `fix(models): give the Codex model sort one consistent order` |

## Scope and differences from upstream

- Decision: branch from release candidate commit `aaca8cb70` without waiting for the port of upstream PR 2270 and without stacking on it. The branch was rebased onto `main` twice, last at `4e38c8e04`, without conflicts. No edit overlaps and nothing here depends on its code. Source: approved plan, confirmed by the coordinating thread.
- Decision: keep the finished list, including the options for the Fast service tier and any built-in (static) options added to fill gaps, keyed by the model records and the static options. Upstream PR 1060 keeps only the mapped and sorted options. Reason: the later steps also parse every option on every call. Source: approved plan.
- Decision: helpers that other menus call keep reading the saved list only when a name needs it. Upstream PR 1590 reads it up front and gives the sort helper an empty default. Reason: `testOrdinaryLegacyParsingDoesNotLoadDiscoveryMetadata` requires the lazy read, and an empty default could reorder other menus. Source: approved plan.
- Decision: a list supplied by a window that contains only blank model IDs falls back to the saved list, as in upstream PR 1590. The distribution returned a placeholder plus the static options. Reason: such a list names no usable model, and keeping the old result needs a second mode in the cache key. Source: approved plan.
- Decision: take the record passing from upstream PR 1590 (`26ccf4fa8`). Without it, a list built between publishing the live list and saving it could keep a wrong label in the cache. Source: approved plan.
- Decision: take the correction for the cyclic sort from upstream PR 813 (`bceae12d1`), which upstream already had before PR 1060, but not its order. Upstream puts the default option ahead of its own model's lower efforts. `testDynamicCatalogRetainsFrozenDefaultAndEffortOrdering` requires Low before a default High here, so the model that holds the default option comes first as a whole. Source: design review finding and the coordinating thread.
- Decision: leave out the workspace changes from upstream PR 1059. They were already in the parent of upstream PR 1060's merge commit (`668bc9a3a`). Source: approved plan.

## 1. Time the list build before the port

- Evidence: a throwaway test in the debug build at `aaca8cb70`, with a load average of about 30 and no other coordinated build running. The planned limit for one list build is 100 ms, because one still runs on the main thread after each change to the list.

| Median time | 6-model test fixture (125 options) | Real saved Codex list (9 models, 149 options) |
|---|---|---|
| One list build, 21 samples | 6.5 ms | 14.3 ms |
| Resolving the four roles after a list change, 5 samples | 229 ms | 473 ms |
| Resolving the four roles again, 20 samples | 209 ms | 466 ms |

- Decision: go ahead. One pass over the roles costs about 32 list builds, as the code reading predicted. One pass is about half a second with the real list, so the reported freezes of 11 to 90 seconds also need many redraws or another cause. These timings can't tell the two apart. Source: orchestrator judgment.

## 2. Build each list from one set of records

- Decision: `resolvedOptions` chooses the records in one place and passes them to the sort, the labels, the Fast variants, and the merge with the static options. It reads the registry's cleaned records instead of cleaning the live models again, and builds the static options' Fast variants only when it returns or merges static options. Source: approved plan.
- Evidence: the changed `testPreferredLiveResolutionUsesProvidedRecordsInsteadOfAmbientCache` and the new `testAdvertisedFastModelKeepsItsOwnIdentityInEveryStep` pass. Four checks each removed one fix, and the matching assertion failed: the Fast label read "GPT-6 Astra Ultra Fast Ultra", the model label read "GPT-5.6 Sol Fast", the sort put `gpt-5.6-fast` after `gpt-5.6-luna`, and `gpt-5.6-sol-low` was missing from the list.
- Evidence: seven suites passed together (55 tests): `CodexDiscoveredEffortTests`, `CodexModelSpecifierModelRefreshTests`, `ModelPickerStringOrderingTests`, `CodexModelPollingServiceTests`, `AgentModelCatalogModelRefreshTests`, `AutoRecommendationEngineModelRefreshTests`, and `DirectModelCatalogRefreshTests`. After the static Fast variants moved, `CodexDiscoveredEffortTests` passed again. `make dev-format` and `make dev-lint` were clean, and the correctness review ended with no findings.
- Decision: don't take the refactor review's three optional cleanups: computing the equivalence keys once per build, passing the record itself to the label formatter, and parsing a normalized label once instead of twice. Each restructures code that predates the port, and with finished lists kept, a build is rare and takes about 14 ms. Source: orchestrator judgment.

## 3. Keep finished lists in the registry

- Decision: three entries, newest first, each holding the model records, the static options, and the finished list. The registry's lock covers the search and the insert separately, and the list is built outside it. Source: approved plan.
- Decision: when two threads build the same list at once, the later one returns its own copy and doesn't store it. The first version returned the stored copy, and the reuse test then passed even when every search missed. Source: correctness review finding.
- Decision: a stored list can stay in memory after Codex reports different models, but it's returned only to a caller that supplies the same records again. A lookup always chooses its records first, so the cache never gives newer records an older list. A view that keeps its own older model list, as Context Builder does while another agent is selected, still gets the options for that list, as it did before. Source: design review question.
- Evidence: both tests in the new `AgentCodexModelRegistryCacheTests` pass. The reuse test failed with the insert removed and with the search always missing. The input test failed with the static options, the efforts, or the label, description, and default flag left out of the comparison. That suite and the seven from item 2 (57 tests), the `RepoPrompt` build, format, lint, and guardrails passed.
- Evidence: the timing test from item 1 ran again before the sort changed in item 4, with a load average of about 25. The roles, their models and labels, and all 274 options of the two lists matched the first run.

| Median time, real saved Codex list | Before | After | Limit |
|---|---|---|---|
| Resolving the four roles again | 466 ms | 8 ms | 47 ms |
| Resolving the four roles after a list change | 473 ms | 21 ms | 95 ms |
| One list build | 14 ms | 13 ms | 100 ms |

- Evidence: the refactor review found nothing to change in the production code. Its two suggestions for the test file were taken, which shortened it from 154 to 116 lines.

## 4. Give the Codex option sort one consistent order

- Decision: the old comparison was cyclic. With GPT-5.2 High as the default, 5.2 Low came before 5.2 High by effort, 5.2 High before 5.4 Low as the default, and 5.4 Low before 5.2 Low by version. Models now rank as a whole: one that contains a default option comes first, and the rest compare by family, version, and suffix as before. Efforts keep their order inside a model. Nothing shows that the cycle contributed to the freeze. Source: design review finding.
- Evidence: the new `testDefaultModelStaysTogetherAheadOfNewerModelInEitherInputOrder` passes. Without the fix it failed for one of the two input orders with 5.4 Low, 5.2 Low, 5.2 High. The suites from item 3 except `CodexModelSpecifierModelRefreshTests` passed (53 tests), and so did format and lint.
- Evidence: the 149 options of the real saved list keep their order. In the 6-model test fixture, GPT-6.2 Astra used to sit between GPT-6.2 Sol Low, the default, and the other Sol efforts. The Sol efforts now stay together. Resolving the four roles again takes 7 ms with that fixture.
- Decision: the refactor review suggested the shared model fixture for the new test, and it was taken. The test was renamed, because its first name claimed that no input order can matter, which it doesn't check.
- Decision: don't handle two model names that Swift treats as equal but that use different Unicode characters, such as a composed and a decomposed "é". The cross-model comparison can still order them inconsistently, as it could before, and two lists that differ only in this way share one stored list. Every model ID in the real list and in the fixture is plain ASCII. Source: findings of the correctness review and the branch review, judged by the orchestrator.

## Design review

GPT-6.3 Astra reviewed the design during the run and found it sound with changes. It had three findings to fix and two notes.

- Decision: the cyclic sort is fixed in item 4.
- Decision: the second finding belongs to the port of upstream PR 2072, which adds a reasoning effort called Persistent. Its filter can read a different model list from the one that produced the options. The filter isn't on this branch, and keeping finished lists doesn't widen that gap, because the same records still give the same options. Item 3 says how long a stored list can last.
- Decision: the planned live check for a changing model list could pass without a change, because the real list, reported by Codex 0.170.0, already contains GPT-6.3 Astra. The check now uses the full `list_agents` response in a workspace that doesn't restrict agent discovery to role labels, and it counts only if a model or an effort changes between two answers from one app process. Otherwise the change is reported as unobserved.
- Decision: record an existing limit without changing it. After a relaunch, if Codex's first report is empty, the registry sees no change, and the page keeps offering the saved models until a report differs. The port neither causes nor extends this.
- Decision: add no subscription for an open page. It already redraws when Codex reports a changed list, because it observes the API settings object, which publishes that list.
- Decision: names with an ordinary effort suffix, such as `gpt-5.4-high`, are still split without asking what Codex advertises, as `testOrdinaryLegacyParsingDoesNotLoadDiscoveryMetadata` requires. A model that Codex advertised under exactly such a name would still be read as GPT-5.4 at High.
- Decision: of the review's four suggested tests, the changed-effort case is in item 3 and both input orders of the cycle are in item 4. The Persistent filter test belongs to the other port, and the polling test applies only if the polling policy changes.

## Branch review

GPT-6.3 Astra, which didn't write the code, compared the whole branch with upstream PRs 1060, 1590, and 813. It reported no blocker and no should-fix finding.

- Decision: two differences from upstream weren't recorded before, and both stay. The Fast options don't carry the structured effort that upstream PR 1590 gives them, because the distribution's Codex options never had one. The sort omits upstream PR 813's last tie-break by option ID, because options of one model with the same effort have the same ID and only one of them is kept.
- Decision: the Unicode nit is covered in item 4.
- Decision: the input test changes a model's label, description, and default flag together, so it wouldn't notice a comparison that skipped only one of them. It stays as it is, because Swift generates the comparison from every field. Source: orchestrator judgment on a nit.
- Decision: the pull request description names the commit that each validation result belongs to, because the first draft mixed results from before and after item 4.
