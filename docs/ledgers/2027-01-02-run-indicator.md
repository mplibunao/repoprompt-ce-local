# Run ledger: a visible sign for Context Builder and Oracle work

Request: none · Plan: `run-indicator-and-panel-2027-01-02.md` (local, not committed)

The Context Builder tab beside the chat is going to be removed. Until now it was the only place that showed a Context Builder run started by another program. This run shows in every tab when Context Builder or an Oracle works in it, in the tab list, above the message field and in the Cmd-K switcher. It also groups working tabs at the top of the list and stops the labels above and in the message field from being cut.

Each item is a pull request of its own. U4 builds on U3, U5 and U6 on U4, and U7 on U5.

| Item | Outcome | Agent session | Commits |
| --- | --- | --- | --- |
| U3. One wheel for rows and switcher, drawn by Core Animation | done | engineer · Orchestrate 1/5: U3 activity wheel | `perf(agent-mode): turn the running wheel with Core Animation` |
| U6. Working tabs as a section at the top of the list | pending | | |
| U4. Context Builder and Oracle work in rows and switcher | done | pair · Orchestrate 2/5: U4 tab activity in rows and switcher; engineer · Refactor: U4 tab activity; engineer · Fix: U3 wheel colour, then U4 spoken states | `feat(agent-mode): show Context Builder and Oracle work in the tab list` |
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

## U4. Context Builder and Oracle work in rows and switcher

- Decision: running work is copied, not counted. Each window has one `TabActivityStore`, which copies the claim that holds a tab and the list of answering Oracle chats. An end that is skipped can't leave the wheel on. Only failures and the last finished answer are kept as events, in memory. Source: approved plan.
- Decision: opening the tab or dismissing the row marks a failure as seen. The plan put this in `acknowledgeSidebarRunAttention`, but the agent's next run calls that function too and would clear a failure that nobody has seen. Source: the item's agent, orchestrator judgment.
- Decision: a failure that ends a call in a reply instead of an error counts once the call has returned. These are a failed discovery, an empty selection and an answer that timed out. A call that is stopped after such a failure ends as cancelled and shows none. Source: review.
- Decision: a tab counts as open by the workspace's own record of its open tab, which changes first when a tab opens. A failure recorded during the change doesn't stay unseen in the tab that has just opened. Source: the item's agent.
- Decision: when Context Builder's answer fails and a newer question starts in the same tab before the call ends, the failure can show again beside that question. Preventing this took a history of failures for each chat, which the refactoring removed. Source: refactor review, orchestrator judgment.
- Evidence: format, lint, guardrails and the product build are clean. The affected suites and the wheel's own pass on the final code (414 tests). Ten tests are new and five are extended. Nine of the new ones were seen failing without the code they protect, and the tenth checks a pure function. Of the extended ones, only the one for a stopped question was seen failing. The timeout in plan review finding 1 has no test, because the headless answer's limit of four hours can't be replaced in a test.
- Review: three rounds with two reviewers, without an open finding of weight. The refactor review found no fault and led to six simplifications. One of them reads the workspace of a closing tab before the wait, so that a workspace switch can't remove the entry of a copy.
- Plan review, finding 1: fixed. An answer for a workspace that isn't on screen returned its timeout in the reply, and nothing recorded it as a failure. The pill and `Stop` for such an answer belong to U5.
- Plan review, finding 2: fixed. With "Show chats created by MCP tools" off, the row of a failed tab vanished when the tab was opened. A tab in which Context Builder or an Oracle has worked since the app started now stays listed while it is the open tab. Such a tab also gets a row when it is opened later, because telling the two cases apart needs another stored value.
- Plan review, finding 4: declined, because the code already does it. The equatable list inside the sidebar observes the store itself. Its test also passed when the list didn't, so the test was strengthened and fails in that case now.
- Live round, the silent marks: fixed. The row set its title as the label of its whole content, which replaced every label inside. A screen reader heard the title for the plate, the mark and the buttons. The title now stands for the row, and the plate, the mark and the buttons keep their own labels. The mark speaks Context Builder or Oracle with the minutes. The plate speaks an unseen failure and the agent's own states. The switcher's row already spoke them. A test reads this from the accessibility tree of real rows.
- Decision: a question to several Oracles counts as failed only when none answered and none was stopped. Before, stopping it after one Oracle had failed showed a failure. Source: a finding of U5's agent, orchestrator judgment.
- Live round, the steps: the marks, the minutes, the failure and the listing behave as planned, for both values of "Show chats created by MCP tools", and a passing minute redraws no row. The switcher, the shortcuts and the hover text weren't run.
- Deferred: archived rows still set their title over every label inside. The buttons for archiving and dismissing appear only under the mouse pointer. An open switcher keeps the minutes from when it opened.
- Deferred: `agentChatsSidebarSessions(for:)` is used only by tests, on `main` too. It can go when those tests change.
- Known and left: a failure while the agent waits for the user shows only after the agent goes on, because the waiting mark comes first.
