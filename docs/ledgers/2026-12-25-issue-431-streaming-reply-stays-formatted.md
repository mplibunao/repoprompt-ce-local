# Run ledger: a long streaming reply stays formatted

Request: distribution issue #431 · Plan: `431-streaming-reply-stays-formatted-2026-12-25.md`

Keep a streaming reply formatted once it is long enough to be rendered in two parts but has no place to split, without compiling its Markdown on every streamed update.

`MarkdownTextView` has two renderers. The single renderer compiles the whole text. From 20,000 characters or 350 lines, the segmented renderer splits a streaming reply at a blank line and compiles the two parts separately. `MarkdownStreamingFreezeBoundaryResolver.resolveBoundary`, the resolver below, looks for that blank line, the freeze boundary or boundary below.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Keep a streaming reply formatted without a boundary and across renderer switches | done | pair (Claude Code) · Orchestrate 1/1: 431 streaming reply stays formatted | `fix(markdown): keep a long streaming reply formatted when it can't be split`, `fix(markdown): show compiled text when a hidden window is shown after a switch`, `fix(markdown): keep first paint and long streams cheap` |

## 1. Keep a streaming reply formatted without a boundary and across renderer switches

- Cause: the view chose its renderer by whether a boundary exists, but cleared the single renderer's compiled text on length alone. A long reply without a boundary showed the cleared single renderer, which is the source text, and nothing scheduled another compile.
- Upstream: checked at `3e409f78a`. Upstream doesn't have this defect. Upstream PR 2049 (`925303a4e`) replaced this splitter with a chunk planner, and a text without a cut goes through one ordinary renderer. The version before it has the same length-only check. Upstream's last reply never takes the streaming path, because its conclusion rows are always built as not streaming.
- Decision: fix the check here instead of porting upstream PR 2049, which changes 39 files, adds two caches, and compiles more often. The commit has no `Upstream-Ref`. Source: approved plan.
- Decision: one boundary value picks the renderer and decides whether the single renderer is cleared. Thresholds, compile tiers and the resolver are unchanged. Source: approved plan.
- Decision: the view resolves that value when it is built, not in its body. Publishing compiled text evaluates the body again with the same text, and the second search could take a second. Source: pull request review.
- Decision: switching renderers also showed source text, for about 67 ms when a boundary appeared and 85 ms when the reply ended. The first compile after a switch now runs inline, inside the update that switches. This includes a session opened onto a long streaming reply that has a boundary: its first paint waits until both parts have compiled. Every other first mount in a visible window still queues its compile. Source: approved plan.
- Decision: the inline compile also runs when a hidden window is shown, but only for a view that returns from the segmented renderer and for the two parts. A long reply that ended while its window was hidden had lost its compiled text to the switch, and showing the window installed the source first. A short reply kept its formatting there. Source: independent review.
- Decision: every other row that first mounted in a hidden window queues its compile. The second commit compiled those rows inline too, and the transcript mounts all its rows at once, so the first frame waited for all of them. The view now remembers that the segmented renderer took over (`wasSegmented`). Source: pull request review, confirmed by the measurement below.
- Decision: an append is recognized by comparing bytes, not characters. A combining accent at the start of an append changes the last character before it, which made the append look like a replacement and compiled the whole reply at once. Source: pull request review.
- Decision: `compileMarkdown` no longer checks for task cancellation. Its queued caller checks right before the call, and an inline compile called from a cancelled task would have published nothing and scheduled nothing. Source: pull request review.
- Decision: one change handler observes the render request and the window's visibility together. With two handlers, text arriving in the update that shows a hidden window could compile before the view records that the window was shown. The transcript would then miss the signal, `revealedMarkdownInstalls`, that makes it follow the revealed text. Source: design critique of the plan.
- Decision: clearing the single renderer also clears its pending-reveal flag, `isRevealCompilePending`, because it cancels the compile that flag describes. Source: design critique of the plan.
- Decision: the no-boundary test uses one kind of text instead of the plan's four. The view sees only that no boundary exists, and the other three tested the unchanged resolver. The measurements below cover their different costs. Source: refactor review.
- Decision: the refactor loop skipped its plan step, because the review gave each edit and its location. Its suggestion to remove a repeated visibility check and an unused time parameter was declined: both were there before this change. Source: orchestrator judgment.
- Evidence, cost: main-thread CPU in a debug build, in an off-screen window, over 60 updates of 100 characters that cross the limit. No update showed source text.

  | Reply without a boundary | Update spacing | Compiles in 60 updates | CPU per update |
  | --- | --- | --- | --- |
  | Numbered lines | 75 ms (Codex) | 9 | 8.9 ms |
  | Short list lines, past 350 lines but under 20,000 characters | 75 ms | 12 | 10.9 ms |
  | 1,500-character paragraphs | 75 ms | 9 | 8.0 ms |
  | Code block without blank lines | 75 ms | 9 | 5.9 ms |
  | Code block, blank line every 5 lines | 75 ms | 9 | 18.5 ms |
  | Numbered lines | 270 ms (Claude, which flushes every 250 ms) | 32 | 27.9 ms |

- Evidence, cost of a longer reply: growing from 17,000 to 40,523 characters of numbered lines at 60 ms spacing, an update took 20.7 ms with the defect, 62.1 ms with a compile on every update, and 6.5 ms with the single renderer under the streaming cadence, which compiled 35 times in 380 updates. These runs measured the renderers before the fix was written. One compile, install and layout takes 108 ms at 40,523 characters and 236 ms at 116,585.
- Evidence, Claude replies: the existing cadence compiles on about every second Claude update, because its 0.25 s quiet window ends before the next flush. A Claude update therefore takes more CPU than with the defect, and about half as much as compiling on every update.
- Evidence, renderer switches in a visible window: sampled after Core Animation's commit, neither switch shows source text. Without the inline compile, the same sampling shows it at both.
- Evidence, showing a hidden window whose rows never compiled: median of 5 runs in a debug build, time to the first frame.

  | Rows | Second commit | Third commit |
  | --- | --- | --- |
  | 60 rows of 1,500 characters | 257 ms | 9 ms |
  | 60 rows of 6,000 characters | 1,857 ms | 18 ms |

- Evidence, byte comparison: 0.07 ms at 40,000 characters and 0.18 ms at 100,000 in a release build, about what the existing character count takes.
- Evidence, tests: three new tests in `MarkdownPresentationUpdateTests` fail without the change, because the view shows its source text, and pass with it. `testStreamingMarkdownStaysFormattedWithoutFreezeBoundary` covers a reply without a boundary, and checks that its next compile waits out the cadence's quiet window. `testRendererSwitchesShowCompiledTextInTheSameLayout` covers both switches. `testRevealAfterHiddenRendererSwitchShowsCompiledTextInTheSameLayout` covers a switch in a hidden window, and checks that nothing compiles while hidden and that the reveal signal is sent once. The third commit adds one check for each review finding, and each fails on the second commit: `testRevealQueuesFirstCompileOfARowMountedWhileHidden`, `EnhancedMarkdownBareURLTests/testAppendThatCompletesACharacterWaitsForTheStreamingCadence`, and a count of boundary searches in the no-boundary test, which was 3 for 2 appends and is now 2. `MarkdownPresentationUpdateTests`, `EnhancedMarkdownBareURLTests` and `AgentTranscriptRowBoundaryTests` run 30 tests with no failures. `make dev-format` changed no file, and `make dev-lint` and `make dev-swift-build PRODUCT=RepoPrompt` pass.
- Evidence, item review: the implementing agent's review found nothing to change in the first commit. In the second it corrected one comment. The refactor review's follow-up found nothing more.
- Evidence, independent review by a GPT-6.3 Astra agent of the first commit: no blocker, one should-fix, two nits, all fixed. The should-fix is the hidden-window decision above. The nits were the missing cadence check in the no-boundary test, and two sentences in this ledger that claimed more than the code did.
- Evidence, pull request reviews of the first two commits by a Gemini Neon agent and a GPT-6.3 Astra agent: no blocker, three should-fix, one nit, all fixed in the third commit.
- Deferred: `resolveBoundary` has no issue yet for its cost on text with many blank lines. It rescans the text before each blank line on every streamed update, on the main thread. An open code block with a blank line every 2 lines took 135 ms at 40,000 characters and 1.09 s at 100,000. It did so before this change.
- Deferred: a stale reveal signal has no issue yet. When a request returns to the text that was compiled last while a compile from showing the window is still queued, the view neither cancels that compile nor clears `isRevealCompilePending`. The next compile then sends `revealedMarkdownInstalls`, and a transcript that follows its bottom scrolls once more than needed. It did so before this change.
- Deferred: the resolver treats three backticks inside a code block opened with four as its end, so it can split the block there and show the rest as prose. It has no issue yet, and it did so before this change.
