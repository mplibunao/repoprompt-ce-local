# Run ledger: a long streaming reply stays formatted

Request: distribution issue #431 · Plan: `431-streaming-reply-stays-formatted-2026-12-25.md`

Keep a streaming reply formatted once it is long enough to be rendered in two parts but has no place to split, without compiling its Markdown on every streamed update.

`MarkdownTextView` has two renderers. The single renderer compiles the whole text. From 20,000 characters or 350 lines, the segmented renderer splits a streaming reply at a blank line, called the boundary below, and compiles the two parts separately.

| Item | Outcome | Agent session | Commits |
|------|---------|---------------|---------|
| 1. Keep a streaming reply formatted without a boundary and across renderer switches | done | pair (Claude Code) · Orchestrate 1/1: 431 streaming reply stays formatted | `fix(markdown): keep a long streaming reply formatted when it can't be split` |

## 1. Keep a streaming reply formatted without a boundary and across renderer switches

- Cause: the view chose its renderer by whether a boundary exists, but cleared the single renderer's compiled text on length alone. A long reply without a boundary showed the cleared single renderer, which is the source text, and nothing scheduled another compile.
- Upstream: checked at `3e409f78a`. Upstream doesn't have this defect. Upstream PR 2049 (`925303a4e`) replaced this splitter with a chunk planner, and a text without a cut goes through one ordinary renderer. The version before it has the same length-only check. Upstream's last reply never takes the streaming path, because its conclusion rows are always built as not streaming.
- Decision: fix the check here instead of porting upstream PR 2049, which changes 39 files, adds two caches, and compiles more often. The commit has no `Upstream-Ref`. Source: approved plan.
- Decision: the view resolves the boundary once per body evaluation. That value picks the renderer and decides whether the single renderer is cleared. Thresholds, compile tiers and the resolver are unchanged. Source: approved plan.
- Decision: switching renderers also showed source text, for about 67 ms when a boundary appeared and 85 ms when the reply ended. The first compile after a switch now runs inline, inside the update that switches. This includes a session opened onto a long streaming reply that has a boundary: its first paint waits for one compile of the reply. Every other first mount still queues its compile. Source: approved plan.
- Decision: one change handler observes the render request and the window's visibility together. With two handlers, text arriving in the update that shows a hidden window could compile inline first and lose the signal that makes the transcript follow the revealed text. Source: design critique of the plan.
- Decision: clearing the single renderer also clears its pending-reveal flag, because it cancels the compile that flag describes. Source: design critique of the plan.
- Decision: the no-boundary test uses one kind of text instead of the plan's four. The view sees only that no boundary exists, and the other three tested the unchanged resolver. The measurements below cover their different costs. Source: refactor review.
- Decision: the refactor loop skipped its plan step, because the review gave each edit and its location. Its suggestion to remove a repeated visibility check and an unused time parameter was declined: both were there before this change. Source: orchestrator judgment.
- Evidence, cost: main-thread CPU in a debug build, in an off-screen window, over 60 updates of 100 characters that cross the limit. No update showed source text.

  | Reply without a boundary | Update spacing | Compiles in 60 updates | CPU per update |
  | --- | --- | --- | --- |
  | Numbered lines | 75 ms (Codex) | 9 | 8.9 ms |
  | Short list lines, under 20,000 characters | 75 ms | 12 | 10.9 ms |
  | 1,500-character paragraphs | 75 ms | 9 | 8.0 ms |
  | Code block without blank lines | 75 ms | 9 | 5.9 ms |
  | Code block, blank line every 5 lines | 75 ms | 9 | 18.5 ms |
  | Numbered lines | 270 ms (Claude, which flushes every 250 ms) | 32 | 27.9 ms |

- Evidence, cost of a longer reply: growing from 17,000 to 40,523 characters of numbered lines at 60 ms spacing, an update took 20.7 ms with the defect, 62.1 ms with a compile on every update, and 6.5 ms with the single renderer under the streaming cadence, which compiled 35 times in 380 updates. These runs measured the renderers before the fix was written. One compile, install and layout takes 108 ms at 40,523 characters and 236 ms at 116,585.
- Evidence, Claude replies: the existing cadence compiles on about every second Claude update, because its 0.25 s quiet window ends before the next flush. A Claude update therefore takes more CPU than with the defect, and about half as much as compiling on every update.
- Evidence, renderer switches: sampled after Core Animation's commit, neither switch shows source text. Without the inline compile, the same sampling shows it at both.
- Evidence, tests: `MarkdownPresentationUpdateTests/testStreamingMarkdownStaysFormattedWithoutFreezeBoundary` and `/testRendererSwitchesShowCompiledTextInTheSameLayout` fail on the unchanged source because the view shows its source text, and pass with the change. With them, `MarkdownPresentationUpdateTests`, `EnhancedMarkdownBareURLTests` and `AgentTranscriptRowBoundaryTests` ran 27 tests with no failures. `make dev-format` changed nothing, and `make dev-lint` and `make dev-swift-build PRODUCT=RepoPrompt` pass.
- Evidence, item review: the implementing agent's review found nothing to change, before and after the refactor. The refactor review's follow-up found nothing more.
- Found, not fixed: `resolveBoundary` rescans the text before each blank line on every body evaluation, on the main thread. An open code block with a blank line every 2 lines took 135 ms at 40,000 characters and 1.09 s at 100,000. It did so before this change.
