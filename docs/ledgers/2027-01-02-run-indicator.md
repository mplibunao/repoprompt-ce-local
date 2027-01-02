# Run ledger: a visible sign for Context Builder and Oracle work

Request: none · Plan: `run-indicator-and-panel-2027-01-02.md` (local, not committed)

The Context Builder tab beside the chat is going to be removed. Until now it was the only place that showed a Context Builder run started by another program. This run shows in every tab when Context Builder or an Oracle works in it, in the tab list, above the message field and in the Cmd-K switcher. It also groups working tabs at the top of the list and stops the labels above and in the message field from being cut.

Each item is a pull request of its own. U4 builds on U3, U5 and U6 on U4, and U7 on U5.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| U3. One wheel for rows and switcher, drawn by Core Animation | done | engineer · Orchestrate 1/5: U3 activity wheel | `perf(agent-mode): turn the running wheel with Core Animation` |
| U6. Working tabs as a section at the top of the list | pending | | |
| U4. Context Builder and Oracle work in rows and switcher | pending | | |
| U5. Pills with progress, Stop and the finished answer | pending | | |
| U7. Labels that shorten, and Interview in the Workflow menu | pending | | |

## U3. One wheel for rows and switcher, drawn by Core Animation

- Decision: this is a hand-written port of upstream PR 1073. Like upstream PR 1166, the wheel rests while its window can't be seen. It reads `windowIsPresentationVisible`, which the app already has and other views use. The approved plan had an observer in the view itself, because it overlooked that value. Source: the item's agent, and orchestrator judgment.
- Decision: differences from upstream. With Reduce Motion the wheel is a still, closed ring. The switcher uses the same wheel, which stood still there. A change of the system's accent colour is observed, so the colour doesn't depend on a change of appearance. Source: approved plan for the first two, the item's agent for the third.
- Commit review, the finding about the wheel: fixed. The wheel kept its animation while a view above it was hidden. It now rests then too, and two new rows of the test fail without that. In the debug app, collapsing the session list lowered the window server's processor use by about 3.5 points, which is what one wheel costs, and the rows left the accessibility tree. The wheel rests there.
- Live round, the colour: fixed. With the accent colour graphite the wheel was blue, because `NSColor(Color.accentColor)` gives blue for graphite alone. Upstream's wheel has this too. It now takes `NSColor.controlAccentColor`, and a throwaway program showed the same colour as the old arc for graphite, red and blue, in light and dark. The first comparison had missed this.
- Decision: there is no test for the colour, because it would fail only on a Mac with graphite. Source: orchestrator judgment.
- Live round, the label "Running": a screen reader didn't get it from a row, before this change or after it, because the row's title replaces every label inside the row. U4 corrects that.
- Evidence: format, lint, guardrails and the product build are clean. `AgentRowActivityArcLayerViewTests` (2 tests), `AgentSidebarRenderingTests` (36) and `WindowPresentationVisibilityLifecycleTests` (1) pass. Both new tests fail when the rest in hidden windows and the protection against a second animation are removed.
- Review: two rounds with two reviewers, without a fault in the product code. The refactor review led to one rename.
- Left out: upstream PR 1672, which builds the transcript's spinner only while it is shown. It is a different indicator.
- Known and left: the accent-coloured wheel is hard to see on the selected row of the switcher, whose background has the same colour. The old arc had that too.
