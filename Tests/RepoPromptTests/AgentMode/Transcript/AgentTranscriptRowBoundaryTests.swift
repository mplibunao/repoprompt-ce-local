#if DEBUG
    import AppKit
    import Combine
    import Markdown
    @testable import RepoPromptApp
    import RepoPromptDomainRuntime
    import SwiftUI
    import XCTest

    /// Contracts of the equatable transcript row boundary, `AgentTranscriptRow`, and of where the
    /// transcript scrolls when a hidden window is shown again.
    ///
    /// The hosted tests render the production Agent Mode detail view in a window that's never ordered
    /// on screen, and observe rows through `AgentTranscriptTailRenderProbe`.
    @MainActor
    final class AgentTranscriptRowBoundaryTests: XCTestCase {
        private var fixture: TranscriptFixture?
        private var previousStoragePath: String?
        private var previousAutoStart = false
        private var previousFont: FontScalePreset = .normal
        private var previousPerfOverride: Bool?
        private var storageRoot: URL?

        override func setUp() async throws {
            try await super.setUp()
            _ = NSApplication.shared
            previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            previousFont = FontScaleManager.shared.preset
            previousPerfOverride = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            previousStoragePath = UserDefaults.standard.string(forKey: "GlobalCustomStorageURL")
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentTranscriptRowBoundaryTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            storageRoot = root
            UserDefaults.standard.set(
                root.appendingPathComponent("state/Workspaces", isDirectory: true).path,
                forKey: "GlobalCustomStorageURL"
            )
        }

        override func tearDown() async throws {
            AgentTranscriptTailRenderProbe.sink = nil
            await fixture?.close()
            fixture = nil
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previousPerfOverride)
            if FontScaleManager.shared.preset != previousFont {
                FontScaleManager.shared.setPreset(previousFont)
            }
            if let previousStoragePath {
                UserDefaults.standard.set(previousStoragePath, forKey: "GlobalCustomStorageURL")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalCustomStorageURL")
            }
            if let storageRoot {
                try? FileManager.default.removeItem(at: storageRoot)
            }
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            try await super.tearDown()
        }

        // MARK: - Hosted contracts

        /// A provider delta that changes only the streaming tail re-renders only the tail. No settled
        /// bubble is evaluated, and the settled user row's native text view isn't updated and keeps its
        /// identity, storage, and selection.
        func testTailDeltaKeepsSettledRowsUnchanged() async throws {
            let fixture = try await makeFixture(hosted: true)
            let userView = try await fixture.settledUserView()
            fixture.assertRendered([Row.user0, Row.opener0, Row.ordinaryError, Row.loginError, Row.opener2])
            let selection = NSRange(location: 8, length: 12)
            userView.setSelectedRange(selection)
            let storage = userView.attributedString()
            try await fixture.waitForQuiet()
            fixture.recorder.resetCounts()
            let publications = PublicationCounter(fixture.store)

            // The Codex coordinator's delta path: buffering, mutation, admission, and publication.
            let expectedText = fixture.streamTailDelta(" TAILDELTA")
            try await fixture.waitUntil("the delta reaches the tail's native text view") {
                fixture.rowText(Row.tail, contains: "TAILDELTA")
            }
            try await fixture.waitForQuiet()

            XCTAssertEqual(publications.count, 1)
            XCTAssertEqual(fixture.session.items.last?.text, expectedText)
            XCTAssertEqual(fixture.store.snapshot.presentation.visibleRows.last?.text, expectedText)
            XCTAssertEqual(Set(fixture.recorder.bodies.keys), [Row.tail], "only the tail may re-render")
            XCTAssertEqual(fixture.recorder.nativeUpdates[Row.user0, default: 0], 0)
            XCTAssertTrue(fixture.attachedViews(Row.user0).contains { $0 === userView })
            XCTAssertEqual(userView.selectedRange(), selection)
            XCTAssertTrue(userView.attributedString().isEqual(to: storage))
        }

        /// A new running status redraws no mounted row, so a Codex reasoning title doesn't cost a bubble
        /// body per finished message. A changed reasoning effort, which the handoff menu shows, still
        /// redraws the message rows but not the tool rows, which have no menu.
        func testRunningStatusChangeKeepsMountedRowsUnchanged() async throws {
            let fixture = try await makeFixture(hosted: true)
            _ = try await fixture.settledUserView()
            fixture.assertRendered([Row.user0, Row.user1, Row.bashCall, Row.bashResult, Row.opener2, Row.tail])
            try await fixture.waitForQuiet()

            var finishedBlockIDs: Set<String> = []
            for rowID in [Row.user0, Row.user1] {
                let block = try XCTUnwrap(
                    fixture.store.snapshot.presentation.visibleBlocks.first { block in
                        block.rows.contains { $0.id == rowID }
                    },
                    "a visible block must hold the finished row"
                )
                finishedBlockIDs.insert(block.id)
            }

            // The view replaces another tab's snapshot with `.empty`, whose rows stay equal whatever the
            // status does. Rows that can't be forked have no handoff values that could differ.
            let before = fixture.vm.ui.runInteraction.snapshot
            let title = "Checking the parser"
            guard before.currentTabID == fixture.tabID,
                  before.runState == .running,
                  before.canForkCurrentSession,
                  before.runningStatusText != title
            else {
                throw FixtureFailure("the run snapshot must belong to the fixture's tab, be running, and be forkable")
            }
            var expected = before
            expected.runningStatusText = title
            fixture.recorder.resetCounts()
            let publications = PublicationCounter(fixture.store)

            // A Codex title reaches the view model through the session, and the refresh publishes it.
            fixture.session.runningStatusText = title
            fixture.vm.updateBindingsFromSession(fixture.session)
            try await fixture.waitUntil("the detail view builds the finished rows' blocks again") {
                fixture.recorder.builtBlockIDs.isSuperset(of: finishedBlockIDs)
            }
            try await fixture.waitForQuiet()

            XCTAssertEqual(fixture.vm.ui.runInteraction.snapshot, expected)
            XCTAssertEqual(publications.count, 0, "the transcript itself didn't change")
            let redrawn = fixture.recorder.bodies.keys.map { fixture.item($0) }
                .sorted { $0.sequenceIndex < $1.sequenceIndex }
            XCTAssertTrue(
                redrawn.isEmpty,
                "a status change redrew rows (sequence index, kind): \(redrawn.map { "\($0.sequenceIndex) \($0.kind)" })"
            )

            // A changed effort is a handoff default, so the user and assistant message rows must redraw.
            // Without this, rows that never receive the defaults would pass the check above. The tool
            // rows show no menu, so they must stay untouched. The new effort differs from whatever the
            // session already has, so saved preferences can't make the control a no-op.
            let effort = fixture.session.selectedReasoningEffortRaw == "high" ? "medium" : "high"
            fixture.recorder.resetCounts()
            fixture.session.selectedReasoningEffortRaw = effort
            fixture.vm.updateBindingsFromSession(fixture.session)
            try await fixture.waitUntil("a changed effort redraws a user row and an assistant row") {
                [Row.user0, Row.opener2].allSatisfy { fixture.recorder.bodies[$0] != nil }
            }
            try await fixture.waitForQuiet()
            XCTAssertEqual(
                Set(fixture.recorder.bodies.keys).intersection([Row.bashCall, Row.bashResult]),
                [],
                "tool rows have no handoff, so a changed default has nothing to tell them"
            )
        }

        /// A change to one row's text, runtime footer, live Bash execution, or recent-assistant
        /// membership updates that row and no other.
        func testChangedRowInputsReachTheirConsumers() async throws {
            let fixture = try await makeFixture(hosted: true)
            _ = try await fixture.settledUserView()
            try await fixture.waitUntil("the Bash card reports its completed result") {
                fixture.toolCards.states[Row.bashResult]?.bashPhase == .completed
            }
            try await fixture.waitForQuiet()

            // Own text, through source mutation and the derived refresh.
            try await fixture.expectReRenderedRows([Row.opener2], "own text") {
                fixture.mutateSource(Row.opener2) { $0.text = "Opener CHANGEDTEXT" }
            } until: {
                fixture.rowText(Row.opener2, contains: "CHANGEDTEXT")
            }

            // Runtime footer: the row shows its own footer's status.
            try await fixture.expectReRenderedRows([Row.opener2], "runtime footer") {
                fixture.setRuntimeFooter(Row.opener2, statusText: "FOOTERSTATUS")
            } until: {
                fixture.recorder.footerTexts[Row.opener2] == "FOOTERSTATUS"
            }

            // Live Bash execution: the card shows the live state, then its stored result once the
            // execution entry is gone.
            try await fixture.expectReRenderedRows([Row.bashResult], "live Bash execution", requiresBubbleBody: false) {
                fixture.publish { snapshot in
                    snapshot.activeBashLiveExecutionByItemID[Row.bashResult] = Fixture.liveBashExecution
                }
            } until: {
                fixture.toolCards.states[Row.bashResult]?.bashPhase == .live
            }
            try await fixture.expectReRenderedRows([Row.bashResult], "Bash execution removed", requiresBubbleBody: false) {
                fixture.publish { snapshot in
                    snapshot.activeBashLiveExecutionByItemID[Row.bashResult] = nil
                }
            } until: {
                fixture.toolCards.states[Row.bashResult]?.bashPhase == .completed
            }

            // Recent-assistant membership: a long settled answer renders collapsed until it's recent.
            XCTAssertFalse(fixture.rowText(Row.longConclusion0, contains: "COLLAPSEMARK"))
            try await fixture.expectReRenderedRows([Row.longConclusion0], "recent membership") {
                fixture.publish { snapshot in
                    snapshot.presentation = snapshot.presentation.addingRecentAssistant(Row.longConclusion0)
                    snapshot.presentationRevision += 1
                }
            } until: {
                fixture.rowText(Row.longConclusion0, contains: "COLLAPSEMARK")
            }
        }

        /// Theme, font, and window focus still update mounted rows behind the boundary, without
        /// replacing the settled row's native text view.
        func testThemeFontAndFocusStillUpdateMountedRows() async throws {
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            if FontScaleManager.shared.preset != .normal {
                FontScaleManager.shared.setPreset(.normal)
            }
            let fixture = try await makeFixture(hosted: true)
            let userView = try await fixture.settledUserView()
            fixture.setRuntimeFooter(Row.opener2, statusText: "Working")
            try await fixture.waitUntil("the settled row's live footer renders unfocused") {
                fixture.recorder.footerTexts[Row.opener2] == "Working"
            }
            try await fixture.waitForQuiet()

            // Theme: every mounted bubble reads the color scheme.
            fixture.recorder.resetCounts()
            fixture.window.appearance = NSAppearance(named: .darkAqua)
            try await fixture.waitUntil("a settled row re-renders for the dark appearance") {
                fixture.recorder.bodies[Row.ordinaryError, default: 0] > 0
            }
            XCTAssertTrue(fixture.attachedViews(Row.user0).contains { $0 === userView })

            // Font: the settled user row's native text takes the new size.
            let normalSize = try XCTUnwrap(userView.firstFontSize)
            FontScaleManager.shared.setPreset(.large)
            try await fixture.waitUntil("the settled user row's native text grows") {
                (userView.firstFontSize ?? 0) > normalSize
            }
            XCTAssertTrue(fixture.attachedViews(Row.user0).contains { $0 === userView })

            // Focus: the settled row's live footer switches to its ticking timer.
            let liveTimerMounts = Self.perfCounter("timeline.messageFooter.liveMount")
            fixture.focus.isFocused = true
            try await fixture.waitUntil("the focused footer mounts its live timer") {
                Self.perfCounter("timeline.messageFooter.liveMount") > liveTimerMounts
            }
            XCTAssertTrue(fixture.attachedViews(Row.user0).contains { $0 === userView })
        }

        /// Text that arrives while the window is hidden is compiled and laid out only after the window is
        /// shown again. A transcript that was following its live bottom follows it there, even when the
        /// text is installed after the scroll that showing the window requests has settled and nothing
        /// changes the presentation afterwards.
        func testPinnedTranscriptFollowsTextLaidOutAfterReveal() async throws {
            let fixture = try await makeFixture(hosted: true)
            _ = try await fixture.settledUserView()

            // The streaming policy delays the compile of a small append to a long reply.
            let reply = fixture.streamTailDelta(Self.paragraphs("Visible", count: 110))
            try await fixture.waitForQuiet()
            fixture.publishStreamingTail(reply)
            try await fixture.waitForQuiet()
            try await waitUntilFollowingLiveBottom(fixture)
            try await fixture.hideWindow()
            fixture.publishStreamingTail(reply + Self.paragraphs("Hidden", count: 3) + " APPENDMARK")
            try await assertFollowsTextInstalledAfterSettle(fixture, marker: "APPENDMARK", "a small append")

            // The compile of a large finished reply holds the main actor past the settle check.
            try await fixture.hideWindow()
            _ = fixture.streamTailDelta(Self.markdown(compilingFor: 2 * Self.revealSettleDelay) + "\n\nFINISHMARK")
            fixture.finishReply()
            try await assertFollowsTextInstalledAfterSettle(fixture, marker: "FINISHMARK", "a finished reply")
        }

        /// A transcript the user scrolled away from its live bottom keeps its position when the text that
        /// arrived while the window was hidden is laid out.
        func testDetachedTranscriptKeepsPositionAfterReveal() async throws {
            let fixture = try await makeFixture(hosted: true, detachable: true)
            _ = try await fixture.settledUserView()
            _ = fixture.streamTailDelta(Self.paragraphs("Visible", count: 12))
            try await fixture.waitForQuiet()
            try await waitUntilFollowingLiveBottom(fixture)
            let position = try await fixture.detachAndScrollUp()

            try await fixture.hideWindow()
            _ = fixture.streamTailDelta(Self.paragraphs("Hidden", count: 40) + " DETACHEDMARK")
            try await fixture.waitForQuiet()
            fixture.focus.isPresentationVisible = true
            try await fixture.waitUntil("the shown window installs the latest text") {
                fixture.rowText(Row.tail, contains: "DETACHEDMARK")
            }
            // The quiet window is longer than a requested scroll takes to run and settle.
            try await fixture.waitForQuiet()

            XCTAssertEqual(fixture.transcriptPosition(), position, accuracy: 1)
            XCTAssertGreaterThan(fixture.transcriptDistanceToBottom(), Self.pinnedBottomTolerance)
        }

        // MARK: - Tool card choices

        /// A tool card keeps the open or closed choice made in its tab when its result is replaced, and
        /// another tab showing the same items starts from the defaults.
        func testToolCardKeepsItsTabsChoiceWhenItsResultIsReplaced() async throws {
            let fixture = try await makeFixture(hosted: false)
            let host = makeCardHost()
            func row(_ item: AgentChatItem, revision: Int, tabID: UUID? = nil) -> some View {
                fixture.row(for: item, tabID: tabID, isMostRecentEdit: true, payloadRevision: revision)
                    .equatable()
                    .id(item.id)
            }

            // A Bash card starts closed. This one was opened while its command ran.
            var bash = fixture.item(Row.bashResult)
            fixture.store.setDisclosureChoice(true, tabID: fixture.tabID, itemID: bash.id)
            bash.toolResultJSON = Fixture.bashResult(statusWord: "running", exitCode: nil)
            host.show(row(bash, revision: 1))
            try await host.waitUntil("the running Bash card reports its state") {
                host.cards.states[bash.id]?.bashPhase == .live
            }
            XCTAssertEqual(host.isOpen(bash.id), true, "an opened Bash card must be open while its command runs")
            bash.toolResultJSON = Fixture.bashResult(statusWord: "completed", exitCode: 0)
            host.show(row(bash, revision: 2))
            try await host.waitUntil("the Bash card reports its completed result") {
                host.cards.states[bash.id]?.bashPhase == .completed
            }
            XCTAssertEqual(host.isOpen(bash.id), true, "an opened Bash card must stay open when its command finishes")

            // The newest edit card decides in its `init` to open for a diff, so opening here shows that a
            // replaced result builds the card again. Then it was closed.
            var edit = AgentChatItem.toolResult(name: "apply_edits", resultJSON: Fixture.editResult(diffLine: nil))
            host.show(row(edit, revision: 1))
            try await host.waitUntil("an edit card without a diff is closed") { host.isOpen(edit.id) == false }
            edit.toolResultJSON = Fixture.editResult(diffLine: "first")
            host.show(row(edit, revision: 2))
            try await host.waitUntil("the newest edit card opens itself for a diff") { host.isOpen(edit.id) == true }
            fixture.store.setDisclosureChoice(false, tabID: fixture.tabID, itemID: edit.id)
            edit.toolResultJSON = Fixture.editResult(diffLine: "second")
            host.show(row(edit, revision: 3))
            try await host.waitUntil("the choice closes the edit card whose diff changed") {
                host.isOpen(edit.id) == false
            }

            let otherTabID = UUID()
            host.show(VStack {
                row(bash, revision: 2, tabID: otherTabID)
                row(edit, revision: 3, tabID: otherTabID)
            })
            try await host.waitUntil("both cards report their state in the other tab") { host.cards.states.count == 2 }
            XCTAssertEqual(host.isOpen(bash.id), false, "another tab's Bash card must start closed")
            XCTAssertEqual(host.isOpen(edit.id), true, "another tab's newest edit card must start open")
        }

        /// The first press on a rebuilt card redraws it even when it returns the card to its default. A
        /// press redraws no other card and doesn't publish the store, and a publication redraws no card.
        func testPressAfterRebuildRedrawsOnlyItsCard() async throws {
            let store = AgentTranscriptUIStore()
            let tabID = UUID()
            let pressed = ProbeLog(store: store, tabID: tabID)
            let neighbor = ProbeLog(store: store, tabID: tabID)
            let host = makeCardHost()
            func show(mount: Int) {
                host.show(VStack {
                    probeCard(pressed, mount: mount)
                    probeCard(neighbor)
                })
            }

            show(mount: 0)
            try await host.waitUntil("both cards appear") { pressed.appearances == 1 && neighbor.appearances == 1 }
            try await host.press(pressed, open: true, until: "a press opens the card")
            XCTAssertNil(neighbor.scope.choice, "a press must not choose for another card in its tab")
            show(mount: 1)
            try await host.waitUntil("the card is built again") { pressed.appearances == 2 }
            try await host.settle(pressed, neighbor)
            XCTAssertEqual(host.isOpen(pressed.scope.itemID), true, "the rebuilt card must keep the choice")
            let neighborBodies = neighbor.bodies
            XCTAssertGreaterThan(neighborBodies, 0, "the neighbor's counter must work")
            let publications = PublicationCounter(store)

            try await host.press(pressed, open: false, until: "the first press after the rebuild closes the card")
            try await host.press(pressed, open: true, until: "the second press opens the card")
            try await host.settle(pressed, neighbor)
            XCTAssertEqual(neighbor.bodies, neighborBodies, "a press must not redraw another card")
            XCTAssertEqual(publications.count, 0, "a press must not publish the store")

            var snapshot = store.snapshot
            snapshot.presentationRevision += 1
            store.update(snapshot)
            try await host.settle(pressed, neighbor)
            XCTAssertEqual(publications.count, 1, "the changed snapshot must be published")
            XCTAssertEqual(neighbor.bodies, neighborBodies, "a card must not observe the store")
        }

        /// A card that opens itself when its result changes stays closed once the user has closed it, in
        /// the same mount and after it's built again. Opening itself records no choice.
        func testAutomaticChangeDoesNotReplaceAChoice() async throws {
            let card = ProbeLog(store: AgentTranscriptUIStore(), tabID: UUID())
            let host = makeCardHost()

            host.show(probeCard(card, opensItselfFor: 1))
            try await host.waitUntil("the card opens itself") { host.isOpen(card.scope.itemID) == true }
            XCTAssertNil(card.scope.choice, "a card that opened itself must store no choice")
            try await host.press(card, open: false, until: "a press closes the card")

            host.show(probeCard(card, opensItselfFor: 2))
            try await host.waitUntil("the card tries to open itself for a changed input") { card.inputChanged }
            try await host.settle(card)
            XCTAssertEqual(card.appearances, 1, "a changed input must not build the card again")
            XCTAssertEqual(host.isOpen(card.scope.itemID), false, "a changed input must not open the card")
            XCTAssertEqual(card.scope.choice, false, "a changed input must not replace the choice")

            host.show(probeCard(card, mount: 1, opensItselfFor: 2))
            try await host.waitUntil("the card is built again") { card.appearances == 2 }
            try await host.settle(card)
            XCTAssertEqual(host.isOpen(card.scope.itemID), false, "the rebuilt card must stay closed")
            XCTAssertEqual(card.scope.choice, false, "the rebuilt card must not replace the choice")
            try await host.press(card, open: true, until: "a press opens the card after the ignored changes")
        }

        /// Removing one tab's session forgets the choices made in that tab and keeps another tab's.
        func testRemovingATabForgetsOnlyItsChoices() async throws {
            let fixture = try await makeFixture(hosted: false)
            let itemID = UUID()
            // Not one of the workspace's compose tabs, as a tab is once it has been stashed.
            let removedTabID = UUID()
            _ = fixture.vm.session(for: removedTabID)
            fixture.store.setDisclosureChoice(true, tabID: fixture.tabID, itemID: itemID)
            fixture.store.setDisclosureChoice(true, tabID: removedTabID, itemID: itemID)

            _ = try await fixture.vm.handleComposeTabsDidRemove(
                [removedTabID],
                reason: .stash,
                workspaceID: XCTUnwrap(fixture.state.workspaceManager.activeWorkspaceID)
            )

            XCTAssertNil(fixture.vm.sessions[removedTabID], "the tab's session must be removed")
            XCTAssertNil(fixture.store.disclosureChoice(tabID: removedTabID, itemID: itemID))
            XCTAssertEqual(fixture.store.disclosureChoice(tabID: fixture.tabID, itemID: itemID), true)
        }

        // MARK: - Row actions

        /// The header cancel action stops the run captured when its row was built, even after a later
        /// row targets another run. A row without an eligible run has no cancel action.
        func testCancelActionTargetsCapturedRun() async throws {
            let fixture = try await makeFixture(hosted: false)
            let cancellations = CallLog()
            let actionOwner = AgentModeViewModel(
                testWindowID: 10960,
                codexControllerFactory: { _, _, _, _, _, _ in
                    StartupTestCodexController(gatesStartup: false)
                },
                mcpRunToolCanceller: { runID, reason in
                    MainActor.assumeIsolated {
                        cancellations.record("\(runID.uuidString) \(reason ?? "")")
                    }
                    return 1
                }
            )
            let runA = UUID()
            let runB = UUID()
            let call = fixture.item(Row.bashCall)
            let rowForRunA = fixture.row(for: call, cancelRunID: runA, agentModeVM: actionOwner)
            let rowForRunB = fixture.row(for: call, cancelRunID: runB, agentModeVM: actionOwner)

            try XCTUnwrap(rowForRunA.cancelAction)()
            try XCTUnwrap(rowForRunB.cancelAction)()

            XCTAssertEqual(cancellations.entries, [
                "\(runA.uuidString) tool_card_header_cancel",
                "\(runB.uuidString) tool_card_header_cancel"
            ])
            XCTAssertNil(fixture.row(for: call, cancelRunID: nil, agentModeVM: actionOwner).cancelAction)
        }

        /// The row's handoff copies the transcript up to its own item and starts from the compared agent
        /// settings, except an effort scoped to one chat. A changed default, or a session that can't be
        /// forked, makes the row unequal, so the menu never keeps old defaults. Performing it hands off
        /// with the agent, model, and effort the user submits, Persistent included.
        func testHandoffPreservesCutoffDefaultsAndSubmittedSelection() async throws {
            let fixture = try await makeFixture(hosted: false)
            let cutoff = fixture.item(Row.conclusion1)
            var run = AgentRunInteractionUISnapshot.empty
            run.canForkCurrentSession = true
            run.selectedAgent = .codexExec
            run.selectedModelRaw = "default-model"
            run.selectedReasoningEffortRaw = "medium"
            let original = fixture.row(for: cutoff, runInteraction: run)
            let config = try XCTUnwrap(original.handoffConfig)

            let clipboard = await config.buildPayloadForClipboard()
            XCTAssertTrue(clipboard.contains("Run the tests"), "the payload covers the rows up to the cutoff")
            XCTAssertFalse(clipboard.contains("LATERMARK"), "the payload stops at the row's item")
            XCTAssertEqual(config.itemID, Row.conclusion1)
            XCTAssertEqual(config.defaultDestinationAgent, .codexExec)
            XCTAssertEqual(config.defaultModelRaw, "default-model")
            XCTAssertEqual(config.defaultReasoningEffortRaw, "medium")

            var modelOnly = run
            modelOnly.selectedModelRaw = "changed-model"
            XCTAssertNotEqual(fixture.row(for: cutoff, runInteraction: modelOnly), original)
            var agentOnly = run
            agentOnly.selectedAgent = .claudeCode
            XCTAssertNotEqual(fixture.row(for: cutoff, runInteraction: agentOnly), original)

            var changed = modelOnly
            changed.selectedAgent = .claudeCode
            changed.selectedReasoningEffortRaw = "low"
            let changedRow = fixture.row(for: cutoff, runInteraction: changed)
            XCTAssertNotEqual(changedRow, original)
            let changedConfig = try XCTUnwrap(changedRow.handoffConfig)
            XCTAssertEqual(changedConfig.defaultDestinationAgent, .claudeCode)
            XCTAssertEqual(changedConfig.defaultModelRaw, "changed-model")
            XCTAssertEqual(changedConfig.defaultReasoningEffortRaw, "low")

            var persistent = run
            persistent.selectedReasoningEffortRaw = "persistent"
            let persistentConfig = try XCTUnwrap(fixture.row(for: cutoff, runInteraction: persistent).handoffConfig)
            XCTAssertNil(persistentConfig.defaultReasoningEffortRaw, "the popover doesn't start at Persistent")

            var unforkable = run
            unforkable.canForkCurrentSession = false
            let unforkableRow = fixture.row(for: cutoff, runInteraction: unforkable)
            XCTAssertNil(unforkableRow.handoffConfig)
            XCTAssertNotEqual(unforkableRow, original)

            try await config.performHandoff(AgentHandoffSelection(
                agent: .claudeCode,
                modelRaw: "submitted-model",
                reasoningEffortRaw: "high"
            ))
            let destination = try XCTUnwrap(
                fixture.vm.sessions.values.first { $0.pendingHandoff.sourceItemID == Row.conclusion1 },
                "the handoff creates a session whose cutoff is the row's item"
            )
            XCTAssertEqual(destination.selectedAgent, .claudeCode)
            XCTAssertEqual(destination.selectedModelRaw, "submitted-model")
            XCTAssertEqual(destination.selectedReasoningEffortRaw, "high")
            XCTAssertTrue(destination.items.contains { $0.text.contains("Run the tests") })
            XCTAssertFalse(destination.items.contains { $0.text.contains("LATERMARK") })

            try await persistentConfig.performHandoff(AgentHandoffSelection(
                agent: .codexExec,
                modelRaw: "default-model",
                reasoningEffortRaw: "persistent"
            ))
            let persistentDestination = try XCTUnwrap(fixture.vm.sessions.values.first {
                $0.pendingHandoff.sourceItemID == Row.conclusion1 && $0.selectedAgent == .codexExec
            })
            XCTAssertEqual(persistentDestination.selectedReasoningEffortRaw, "persistent")
        }

        /// The handoff's list normally has Claude's own default model without an effort. A chat that has an
        /// effort on it still starts with that model, and not with the first one listed, and so does a handoff
        /// that is refreshed while it's chosen. If the list has the default with that effort, that row is taken.
        /// An ID of another provider that isn't listed still gives the first one, also if it ends like an effort.
        func testAHandoffKeepsClaudesOwnDefaultModel() {
            let rows: [(agent: AgentProviderKind, current: String?, preferred: String, listed: [String], expected: String)] = [
                (.claudeCode, nil, "default:low", ["default", "opus"], "default"),
                (.claudeCode, "default:low", "opus", ["default", "opus"], "default"),
                (.claudeCode, nil, "default:low", ["default", "default:low", "opus"], "default:low"),
                (.openCode, nil, "vendor/model:high", ["other", "vendor/model"], "other")
            ]
            for row in rows {
                let options = row.listed.map {
                    AgentModelOption(rawValue: $0, displayName: $0, description: nil, isPlaceholderDefault: $0 == "default", isProviderDefault: false)
                }
                let config = AgentHandoffConfig(
                    itemID: UUID(), defaultDestinationAgent: row.agent, defaultModelRaw: row.preferred, defaultReasoningEffortRaw: nil,
                    availableAgentsProvider: { [row.agent] }, modelOptionsProvider: { _ in options }, windowID: 0,
                    buildPayloadForClipboard: { "" }, performHandoff: { _ in }
                )
                let model = AgentHandoffPopover.initialModelRaw(
                    for: row.agent, preferredModelRaw: row.preferred, config: config, currentModelRaw: row.current
                )
                XCTAssertEqual(model, row.expected, "\(row)")
            }
        }

        /// Login callbacks take part in row equality only through their owner and revision: re-created
        /// callbacks keep the row equal, and a new owner or revision delivers the replacement.
        func testLoginCallbackReplacementRequiresOwnerOrRevisionChange() async throws {
            let fixture = try await makeFixture(hosted: false)
            let calls = CallLog()
            let owner = NSObject()
            let otherOwner = NSObject()
            func action(_ owner: NSObject, revision: UInt64, _ label: String) -> CodexManagedLoginAction {
                CodexManagedLoginAction(
                    ownerID: ObjectIdentifier(owner),
                    revision: revision,
                    browser: { @MainActor _ in
                        calls.record("\(label) browser")
                        return true
                    },
                    deviceCode: { @MainActor _ in
                        calls.record("\(label) device code")
                        return true
                    }
                )
            }
            let loginError = fixture.item(Row.loginError)
            let original = fixture.row(for: loginError, login: action(owner, revision: 0, "original"))

            XCTAssertEqual(original, fixture.row(for: loginError, login: action(owner, revision: 0, "recreated")))
            let revised = fixture.row(for: loginError, login: action(owner, revision: 1, "revised"))
            XCTAssertNotEqual(original, revised)
            XCTAssertNotEqual(original, fixture.row(for: loginError, login: action(otherOwner, revision: 0, "other owner")))

            let authenticated = try await XCTUnwrap(revised.codexManagedLoginAction).browser { _ in }
            XCTAssertTrue(authenticated)
            XCTAssertEqual(calls.entries, ["revised browser"])

            XCTAssertTrue(AgentMessageBubble.offersCodexManagedLogin(for: loginError))
            XCTAssertFalse(AgentMessageBubble.offersCodexManagedLogin(for: fixture.item(Row.ordinaryError)))
        }

        /// A tool summary that an older version saved as a system row is drawn as two lines that can't
        /// be selected. A returned message can hold the same words, and it stays text to copy.
        func testReturnedMessageIsNotDrawnAsAToolSummary() {
            let text = "Explain 2 tools called • 3 files\nand the second line"

            XCTAssertEqual(AgentMessageBubble.legacyTranscriptSummaryLines(for: .system(text))?.primary, "Explain 2 tools called")
            XCTAssertNil(AgentMessageBubble.legacyTranscriptSummaryLines(
                for: .unsentMessageNote(text: text, fileNames: ["notes.txt"], sequenceIndex: 0)
            ))
        }

        // MARK: - Helpers

        private func makeFixture(hosted: Bool, detachable: Bool = false) async throws -> TranscriptFixture {
            let made = try await TranscriptFixture.make(hosted: hosted, detachable: detachable)
            fixture = made
            return made
        }

        /// A card host that closes after the test. If its views go away while a failed wait's error leaves
        /// the test, SwiftUI throws an error of its own, and XCTest reports that one instead.
        private func makeCardHost() -> CardHost {
            let host = CardHost()
            addTeardownBlock { @MainActor in host.close() }
            return host
        }

        /// A probe card in the scope its row would set. A new `mount` builds it again.
        private func probeCard(_ log: ProbeLog, mount: Int = 0, opensItselfFor input: Int? = nil) -> some View {
            DisclosureProbe(log: log, input: input)
                .environment(\.agentTranscriptDisclosureScope, log.scope)
                .id(mount)
        }

        private func waitUntilFollowingLiveBottom(_ fixture: TranscriptFixture) async throws {
            try await fixture.waitUntil("the transcript scrolls and follows its live bottom") {
                fixture.transcriptScrollsPastViewport()
                    && fixture.transcriptDistanceToBottom() <= Self.pinnedBottomTolerance
            }
        }

        /// Shows the window and checks that the tail's deferred text is installed only after the reveal
        /// scroll's settle check, and that the transcript then follows to the bottom of that text.
        private func assertFollowsTextInstalledAfterSettle(
            _ fixture: TranscriptFixture,
            marker: String,
            _ label: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            try await fixture.waitForQuiet()
            XCTAssertFalse(
                fixture.rowText(Row.tail, contains: marker),
                "\(label): a hidden window keeps the text it installed",
                file: file,
                line: line
            )
            let shownAt = ProcessInfo.processInfo.systemUptime
            fixture.focus.isPresentationVisible = true
            try await fixture.waitUntil("\(label): the shown window installs the latest text") {
                fixture.rowText(Row.tail, contains: marker)
            }
            let installedAt = try XCTUnwrap(fixture.recorder.nativeReplacementTimes[Row.tail], label, file: file, line: line)
            XCTAssertGreaterThan(
                installedAt - shownAt,
                Self.revealSettleDelay,
                "\(label): text installed before the settle check doesn't exercise the late follow",
                file: file,
                line: line
            )
            try await fixture.waitUntil("\(label): the transcript follows to the bottom of the installed text") {
                fixture.transcriptDistanceToBottom() <= Self.pinnedBottomTolerance
            }
        }

        /// A transcript following its live bottom keeps the bottom within its clearance.
        private static let pinnedBottomTolerance: CGFloat = 40

        /// How long after its scroll the request made by showing the window checks the bottom again.
        private static let revealSettleDelay = AgentTranscriptScrollIntent
            .bottom(animated: false, reason: .transcriptChangeWhilePinned).settleDelay

        private static func paragraphs(_ label: String, count: Int) -> String {
            (0 ..< count).map { paragraph in
                "\n\n\(label) \(paragraph), long enough to wrap onto a second line in the transcript view."
            }.joined()
        }

        /// Markdown whose compile takes at least `seconds` on this machine.
        private static func markdown(compilingFor seconds: TimeInterval) -> String {
            var sections = 100
            while true {
                let text = (0 ..< sections).map { section in
                    "\n\n## Section \(section)\n\nA **bold** paragraph with `code` and a [link](https://example.com).\n\n- One item"
                }.joined()
                // The first compile also loads fonts, so the faster of two is the one the view repeats.
                let elapsed = (0 ..< 2).map { _ in
                    ContinuousClock().measure {
                        var compiler = EnhancedMarkdownCompiler()
                        _ = compiler.attributedString(from: Document(parsing: text))
                    }
                }.min() ?? .zero
                if elapsed >= .seconds(seconds) {
                    return text
                }
                sections *= 2
            }
        }

        private static func perfCounter(_ key: String) -> Int {
            let counters = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int]
            return counters?[key] ?? 0
        }
    }

    // MARK: - Rows

    /// The fixture transcript, in order. Turn 0 is history, turn 1 is the previous turn, and turn 2 is
    /// the running turn whose last row streams.
    private enum Row {
        /// A settled user message with a URL, so it renders a native text view.
        static let user0 = id(1)
        static let opener0 = id(2)
        /// Longer than ten lines and not recent, so it renders as a collapsed preview.
        static let longConclusion0 = id(3)
        static let user1 = id(4)
        static let bashCall = id(5)
        static let bashResult = id(6)
        static let ordinaryError = id(7)
        static let loginError = id(8)
        /// The previous turn's conclusion, recent while the run is active.
        static let conclusion1 = id(9)
        static let user2 = id(10)
        static let opener2 = id(11)
        static let tail = id(12)

        private static func id(_ value: Int) -> UUID {
            UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
        }
    }

    private enum Fixture {
        static let date = Date(timeIntervalSince1970: 1_800_000_000)
        static let bashInvocationID = UUID(uuidString: "00000000-0000-0000-0000-000000000099")!

        static var items: [AgentChatItem] {
            let longAnswer = "Older conclusion\n\n" + (1 ... 14).map { "Line \($0) of the older answer." }
                .joined(separator: "\n") + "\nCOLLAPSEMARK"
            let completedBash = bashResult(statusWord: "completed", exitCode: 0)
            let rows: [(UUID, AgentChatItemKind, String)] = [
                (Row.user0, .user, "Review https://example.com/spec before changing the parser."),
                (Row.opener0, .assistant, "Reading the parser."),
                (Row.longConclusion0, .assistant, longAnswer),
                (Row.user1, .user, "Run the tests"),
                (Row.bashCall, .toolCall, ""),
                (Row.bashResult, .toolResult, ""),
                (Row.ordinaryError, .error, "Ordinary settled error"),
                (Row.loginError, .error, CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage),
                (Row.conclusion1, .assistant, "The tests ran."),
                (Row.user2, .user, "Now fix the parser LATERMARK"),
                (Row.opener2, .assistant, "Fixing the parser."),
                (Row.tail, .assistant, "Working on it")
            ]
            return rows.enumerated().map { index, row in
                let (id, kind, text) = row
                switch kind {
                case .toolCall:
                    return AgentChatItem(
                        id: id, timestamp: date, kind: .toolCall, text: "", toolName: "bash",
                        toolInvocationID: bashInvocationID, toolArgsJSON: "{\"command\":\"swift test\"}",
                        sequenceIndex: index
                    )
                case .toolResult:
                    return AgentChatItem(
                        id: id, timestamp: date, kind: .toolResult, text: "", toolName: "bash",
                        toolInvocationID: bashInvocationID, toolResultJSON: completedBash, toolIsError: false,
                        sequenceIndex: index
                    )
                default:
                    return AgentChatItem(
                        id: id, timestamp: date, kind: kind, text: text, sequenceIndex: index,
                        isStreaming: id == Row.tail
                    )
                }
            }
        }

        static func bashResult(statusWord: String, exitCode: Int?) -> String {
            BashToolResultParser.resultJSON(
                statusWord: statusWord,
                command: "swift test",
                processID: nil,
                output: "initial output",
                exitCode: exitCode,
                summaryOnly: false
            )
        }

        /// An `apply_edits` result with a one-line diff, or a summary with nothing to open.
        static func editResult(diffLine: String?) -> String {
            let content = diffLine.map { #""card_unified_diff":"@@ -1 +1 @@\n-old\n+\#($0)""# } ?? #""summary_only":true"#
            return #"{"status":"success","edits_requested":1,"edits_applied":1,\#(content)}"#
        }

        static var liveBashExecution: AgentModeViewModel.BashLiveExecutionState {
            AgentModeViewModel.BashLiveExecutionState(
                executionKey: "row-boundary-bash",
                transcriptItemID: Row.bashResult,
                toolName: "bash",
                invocationID: bashInvocationID,
                fallbackSignature: "row-boundary",
                processID: nil,
                command: "swift test",
                statusWord: "running",
                exitCode: nil,
                output: "live output",
                isSummaryOnly: false,
                lastSignalAt: date
            )
        }
    }

    // MARK: - Fixture

    /// A window state over an isolated runtime, with a running, hydrated session holding `Fixture.items`.
    /// When hosted, the production Agent Mode detail view renders in an unordered window with the probe
    /// recording and test-controlled window focus and visibility.
    @MainActor
    private final class TranscriptFixture {
        let recorder = RenderRecorder()
        let toolCards = ToolCardStates()
        let focus = FocusFlag()
        let state: WindowState
        let session: AgentModeViewModel.TabSession
        let tabID: UUID
        private let runtime: MCPDomainRuntime
        private var stressHarness: AgentChatStressHarness?
        private var hostedWindow: NSWindow?
        private var host: NSView?
        private var isClosed = false

        var vm: AgentModeViewModel {
            state.agentModeViewModel
        }

        var store: AgentTranscriptUIStore {
            vm.ui.transcript
        }

        var window: NSWindow {
            hostedWindow!
        }

        private init(runtime: MCPDomainRuntime, state: WindowState, session: AgentModeViewModel.TabSession, tabID: UUID) {
            self.runtime = runtime
            self.state = state
            self.session = session
            self.tabID = tabID
        }

        /// - Parameter detachable: Adds the stress harness, whose force-detach request detaches the
        ///   transcript from its live bottom as a user's scroll does.
        static func make(hosted: Bool, detachable: Bool) async throws -> TranscriptFixture {
            let storage = try XCTUnwrap(UserDefaults.standard.string(forKey: "GlobalCustomStorageURL"))
            let authorityRoot = URL(fileURLWithPath: storage).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "transcript-row-boundary",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await runtime.start()
            let state = WindowState(domainRuntime: runtime)
            WindowStatesManager.shared.registerWindowState(state)
            let manager = state.workspaceManager
            await manager.awaitInitialized()
            let workspace = manager.createWorkspace(name: "Row boundary \(UUID().uuidString.prefix(8))", repoPaths: [], ephemeral: true)
            let switched = await manager.switchWorkspace(to: workspace, saveState: false, reason: "transcriptRowBoundaryTests")
            guard switched.didSwitch, let active = manager.activeWorkspace, let tabID = active.activeComposeTabID else {
                await shutDown(state, runtime: runtime)
                throw FixtureFailure("the fixture workspace did not activate")
            }
            state.promptManager.loadComposeTabsFromWorkspace(active)
            let vm = state.agentModeViewModel
            vm.test_setCurrentTabIDOverride(tabID)
            let session = await vm.ensureSessionReady(tabID: tabID)
            let fixture = TranscriptFixture(runtime: runtime, state: state, session: session, tabID: tabID)
            guard vm.test_installPersistentSessionBinding(
                sessionID: UUID(),
                on: session,
                compareAndSetInWorkspaceID: active.id
            ) != nil else {
                await fixture.close()
                throw FixtureFailure("the fixture's persistent binding did not install")
            }
            session.markCurrentBindingHydrated()
            session.isTranscriptWindowExpanded = true
            session.runState = .running
            let items = Fixture.items
            session.replaceItems(items)
            session.nextSequenceIndex = items.count
            vm.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
            vm.updateBindingsFromSession(session)
            if detachable {
                fixture.stressHarness = AgentChatStressHarness(
                    configuration: AgentChatStressLaunchConfiguration(environment: [
                        "RP_AGENT_STRESS_AUTO_START": "0",
                        "RP_AGENT_STRESS_SHOW_OVERLAY": "0"
                    ]),
                    agentModeViewModel: vm,
                    promptManager: state.promptManager,
                    workspaceManager: manager,
                    windowID: state.windowID
                )
            }
            if hosted {
                fixture.mountDetailView()
            }
            return fixture
        }

        private static func shutDown(_ state: WindowState, runtime: MCPDomainRuntime) async {
            state.beginClose()
            await state.tearDown()
            WindowStatesManager.shared.unregisterWindowState(state)
            _ = await runtime.shutdown()
        }

        private func mountDetailView() {
            let windowID = state.windowID
            let recorder = recorder
            AgentTranscriptTailRenderProbe.sink = { recorder.receive($0) }
            let detail = AgentModeDetailWithSidebarView(
                agentModeVM: vm,
                runtimeMetricsUI: vm.ui.runtimeMetrics,
                statusPillsUI: vm.ui.statusPills,
                contextBuilderAgentVM: state.contextBuilderAgentViewModel,
                oracleViewModel: state.oracleViewModel,
                promptManager: state.promptManager,
                workspaceSearchService: state.workspaceSearchService,
                selectionCoordinator: state.selectionCoordinator,
                stressHarness: stressHarness,
                windowID: windowID,
                currentTabID: tabID,
                codexManagedLoginAction: CodexManagedLoginAction(
                    ownerID: ObjectIdentifier(self),
                    browser: { _ in false },
                    deviceCode: { _ in false }
                )
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            let host = NSHostingView(rootView: HostRoot(detail: detail, focus: focus, toolCards: toolCards, windowID: windowID))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            hostedWindow = window
            self.host = host
        }

        func close() async {
            guard !isClosed else { return }
            isClosed = true
            AgentTranscriptTailRenderProbe.sink = nil
            session.assistantDeltaFlushTask?.cancel()
            session.assistantDeltaFlushTask = nil
            session.pendingAssistantDelta = ""
            vm.removePendingUIRefresh(for: tabID)
            hostedWindow?.contentView = nil
            hostedWindow?.close()
            hostedWindow = nil
            host = nil
            await Self.shutDown(state, runtime: runtime)
        }

        // MARK: Rows

        func item(_ id: UUID) -> AgentChatItem {
            session.items.first { $0.id == id }!
        }

        func row(
            for item: AgentChatItem,
            tabID: UUID? = nil,
            isMostRecentEdit: Bool = false,
            payloadRevision: Int = 0,
            cancelRunID: UUID? = nil,
            runInteraction: AgentRunInteractionUISnapshot = .empty,
            login: CodexManagedLoginAction? = nil,
            agentModeVM: AgentModeViewModel? = nil
        ) -> AgentTranscriptRow {
            AgentTranscriptRow(
                inputs: AgentTranscriptRowInputs(
                    item: item,
                    isMostRecentEditBubble: isMostRecentEdit,
                    windowID: state.windowID,
                    workspaceID: state.workspaceManager.activeWorkspaceID,
                    tabID: tabID ?? self.tabID,
                    suppressAskUserTranscriptUI: false,
                    activeContextBuilderCallID: nil,
                    activeContextBuilderResultID: nil,
                    rawToolResultPayload: nil,
                    rawToolResultPayloadRenderRevision: payloadRevision,
                    cancelRunID: cancelRunID,
                    handoffDefaults: AgentRowHandoffDefaults(from: runInteraction),
                    runtimeFooter: nil,
                    autoExpandEnabled: true,
                    liveBashExecution: nil,
                    isRecentAssistant: false,
                    approvalVisible: false
                ),
                agentModeVM: agentModeVM ?? vm,
                promptManager: state.promptManager,
                contextBuilderAgentVM: state.contextBuilderAgentViewModel,
                codexManagedLoginAction: login
            )
        }

        func attachedViews(_ rowID: UUID) -> [CodeBlockTextView] {
            recorder.attachedViews(for: rowID, in: window)
        }

        func rowText(_ rowID: UUID, contains marker: String) -> Bool {
            attachedViews(rowID).contains { $0.string.contains(marker) }
        }

        /// The distance from the transcript's visible bottom to its document's bottom.
        func transcriptDistanceToBottom() -> CGFloat {
            guard let scrollView = transcriptScrollView(), let document = scrollView.documentView else {
                return .greatestFiniteMagnitude
            }
            let visible = scrollView.documentVisibleRect
            return document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
        }

        func transcriptPosition() -> CGFloat {
            transcriptScrollView()?.documentVisibleRect.minY ?? .nan
        }

        /// Detaches the transcript from its live bottom, scrolls halfway up, and returns the position.
        func detachAndScrollUp() async throws -> CGFloat {
            try XCTUnwrap(stressHarness).requestForceDetach()
            let scrollView = try XCTUnwrap(transcriptScrollView())
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.documentVisibleRect.minY / 2))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            try await waitForQuiet()
            return transcriptPosition()
        }

        func transcriptScrollsPastViewport() -> Bool {
            guard let scrollView = transcriptScrollView(), let document = scrollView.documentView else { return false }
            return document.bounds.height > scrollView.documentVisibleRect.height
        }

        /// The transcript is the hosted window's scroll view with the tallest document.
        private func transcriptScrollView() -> NSScrollView? {
            var tallest: NSScrollView?
            var pending: [NSView] = host.map { [$0] } ?? []
            while let view = pending.popLast() {
                if let scrollView = view as? NSScrollView,
                   (scrollView.documentView?.bounds.height ?? 0) > (tallest?.documentView?.bounds.height ?? 0)
                {
                    tallest = scrollView
                }
                pending.append(contentsOf: view.subviews)
            }
            return tallest
        }

        /// The settled user row's native text view, once it's attached and laid out.
        func settledUserView() async throws -> CodeBlockTextView {
            try await waitUntil("the settled user row renders a native text view") {
                attachedViews(Row.user0).contains { $0.string.contains("example.com") && $0.frame.width > 1 }
            }
            return try XCTUnwrap(attachedViews(Row.user0).first { $0.string.contains("example.com") })
        }

        // MARK: Changes

        /// Sends one delta through the Codex coordinator and returns the tail text it should produce.
        func streamTailDelta(_ delta: String) -> String {
            let existing = session.items.last?.text ?? ""
            let coordinator = vm.test_codexCoordinator
            coordinator.test_enqueueAssistantDelta(delta, session: session)
            coordinator.flushPendingAssistantDelta(session)
            return existing + CodexProviderHelpers.normalizedAssistantDeltaForAppend(existingText: existing, delta: delta)
        }

        func hideWindow() async throws {
            focus.isPresentationVisible = false
            try await waitForQuiet()
        }

        /// Publishes the tail row as a streaming reply with the given text. The projection marks a long
        /// reply that concludes its turn as finished even while it streams, which skips the streaming
        /// compile policy.
        func publishStreamingTail(_ text: String) {
            var tail = item(Row.tail)
            tail.text = text
            tail.isStreaming = true
            publish { snapshot in
                snapshot.presentation = snapshot.presentation.replacingRow(tail)
                snapshot.presentationRevision += 1
            }
        }

        /// Ends the run, leaving the tail as its finished reply.
        func finishReply() {
            session.runState = .completed
            mutateSource(Row.tail) { $0.isStreaming = false }
        }

        func mutateSource(_ rowID: UUID, _ change: (inout AgentChatItem) -> Void) {
            guard let index = session.items.firstIndex(where: { $0.id == rowID }) else { return }
            session.mutateItem(at: index, change)
            vm.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
            vm.updateBindingsFromSession(session)
        }

        /// Gives a row a live runtime footer through the session, so view-model publications keep it.
        func setRuntimeFooter(_ rowID: UUID, statusText: String) {
            session.agentMessageRuntimeFootersByItemID[rowID] = AgentMessageRuntimeFooter(
                itemID: rowID,
                anchorDate: Fixture.date,
                completedDate: nil,
                statusText: statusText
            )
            vm.updateBindingsFromSession(session)
        }

        func publish(_ change: (inout AgentTranscriptUISnapshot) -> Void) {
            var snapshot = store.snapshot
            change(&snapshot)
            store.update(snapshot)
        }

        // MARK: Waiting

        func waitUntil(_ gate: String, _ ready: () -> Bool) async throws {
            try await waitForRendering(in: host, until: gate, ready)
        }

        /// Waits until the probe has been silent for two turns and 0.22 seconds.
        func waitForQuiet() async throws {
            try await waitForQuietRendering(in: host) { recorder.serial }
        }

        /// Checks that the given rows have rendered since the counts were last reset. Without it, a later
        /// count of zero re-renders proves nothing.
        func assertRendered(_ rows: Set<UUID>, file: StaticString = #filePath, line: UInt = #line) {
            let missing = rows.subtracting(recorder.bodies.keys).map { item($0).sequenceIndex }.sorted()
            XCTAssertTrue(missing.isEmpty, "rows never rendered (sequence index): \(missing)", file: file, line: line)
        }

        /// Applies one change and checks that the given rows re-render to reach the expected state, and
        /// that no other row re-renders unless the change re-projected its item. (A derived refresh can
        /// re-project the streaming tail as no longer streaming.)
        ///
        /// - Parameter requiresBubbleBody: Pass false when the changed value reaches its consumer through
        ///   the environment, as a Bash card reads its live execution. A tool row has no handoff closure,
        ///   so no field of its bubble changes and SwiftUI may skip the bubble's body while the card
        ///   updates. `reached` is then the proof that the change arrived, and the row's own body may run
        ///   or not.
        func expectReRenderedRows(
            _ rows: Set<UUID>,
            _ label: String,
            requiresBubbleBody: Bool = true,
            file: StaticString = #filePath,
            line: UInt = #line,
            change: () -> Void,
            until reached: () -> Bool
        ) async throws {
            let itemsBefore = Dictionary(uniqueKeysWithValues: store.snapshot.presentation.visibleRows.map { ($0.id, $0) })
            recorder.resetCounts()
            change()
            try await waitUntil(label, reached)
            try await waitForQuiet()
            XCTAssertTrue(reached(), "\(label): the expected state must hold once rendering settles", file: file, line: line)
            let reprojected = Set(store.snapshot.presentation.visibleRows.filter { item in
                itemsBefore[item.id].map { $0 != item } ?? true
            }.map(\.id))
            let reRendered = Set(recorder.bodies.keys)
            if requiresBubbleBody {
                XCTAssertTrue(rows.isSubset(of: reRendered), "\(label): the changed rows must re-render", file: file, line: line)
            }
            XCTAssertEqual(
                reRendered.subtracting(reprojected).union(rows),
                rows,
                "\(label): unchanged rows re-rendered",
                file: file,
                line: line
            )
        }
    }

    @MainActor
    private func waitForRendering(in host: NSView?, until gate: String, _ ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while ProcessInfo.processInfo.systemUptime < deadline {
            host?.layoutSubtreeIfNeeded()
            if ready() {
                return
            }
            // Services the run loop between readiness checks; only a passing check ends the wait.
            try await Task.sleep(for: .milliseconds(20))
        }
        throw FixtureFailure("timed out waiting until \(gate)")
    }

    /// Waits until the count of render events hasn't changed for two turns and 0.22 seconds.
    @MainActor
    private func waitForQuietRendering(in host: NSView?, events: () -> Int) async throws {
        var count = events()
        var lastChange = ProcessInfo.processInfo.systemUptime
        var quietTurns = 0
        try await waitForRendering(in: host, until: "render quiet window") {
            let now = ProcessInfo.processInfo.systemUptime
            if events() != count {
                count = events()
                lastChange = now
                quietTurns = 0
                return false
            }
            quietTurns += 1
            return quietTurns >= 2 && now - lastChange >= 0.22
        }
    }

    /// Shows one view in an unordered window and records the states its tool cards report.
    @MainActor
    private final class CardHost {
        let cards = ToolCardStates()
        private let host = NSHostingView(rootView: AnyView(EmptyView()))
        private let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        init() {
            window.isReleasedWhenClosed = false
            window.contentView = host
        }

        func close() {
            window.contentView = nil
            window.close()
        }

        func show(_ view: some View) {
            let cards = cards
            host.rootView = AnyView(view.onPreferenceChange(AgentToolCardRenderStatePreferenceKey.self) { states in
                MainActor.assumeIsolated { cards.states = states }
            })
        }

        /// Whether the item's card is open, or nil if it hasn't reported.
        func isOpen(_ itemID: UUID) -> Bool? {
            cards.states[itemID]?.isExpanded
        }

        func waitUntil(_ gate: String, _ ready: () -> Bool) async throws {
            try await waitForRendering(in: host, until: gate, ready)
        }

        /// Writes the choice through the probe's binding and waits until its card reports it.
        func press(_ probe: ProbeLog, open: Bool, until gate: String) async throws {
            try XCTUnwrap(probe.binding).wrappedValue = open
            try await waitUntil(gate) { isOpen(probe.scope.itemID) == open }
        }

        /// Waits until the cards' states and the given probes' bodies stop changing.
        func settle(_ probes: ProbeLog...) async throws {
            try await waitForQuietRendering(in: host) {
                cards.changes + probes.reduce(0) { $0 + $1.bodies }
            }
        }
    }

    /// A card on the production container that, like the production cards, only passes `$isExpanded` on.
    /// With an input, it opens itself when it appears and when the input changes.
    private struct DisclosureProbe: View {
        let log: ProbeLog
        let input: Int?
        @AgentTranscriptDisclosure private var isExpanded = false

        var body: some View {
            let _ = log.bodies += 1
            ToolCardContainer(
                iconName: "hammer",
                title: "Probe",
                debugItemID: log.scope.itemID,
                debugToolName: "probe",
                isExpanded: $isExpanded
            ) {
                SwiftUI.Text("Content")
            }
            .onAppear {
                log.appearances += 1
                log.binding = $isExpanded
                if input != nil {
                    isExpanded = true
                }
            }
            .onChange(of: input) {
                log.inputChanged = true
                isExpanded = true
            }
        }
    }

    /// One probe card's scope, and what the card did.
    @MainActor
    private final class ProbeLog {
        let scope: AgentTranscriptDisclosureScope
        var bodies = 0
        var appearances = 0
        var inputChanged = false
        /// The binding of the latest mount. Writing it stands in for a press on the card's header.
        var binding: Binding<Bool>?

        init(store: AgentTranscriptUIStore, tabID: UUID) {
            scope = AgentTranscriptDisclosureScope(store: store, tabID: tabID, itemID: UUID())
        }
    }

    private struct FixtureFailure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) {
            self.description = description
        }
    }

    /// The hosted root. The window starts unfocused, so footer timers stay out of the counts until a
    /// test focuses it.
    private struct HostRoot: View {
        let detail: AgentModeDetailWithSidebarView
        @ObservedObject var focus: FocusFlag
        let toolCards: ToolCardStates
        let windowID: Int

        var body: some View {
            detail
                .environment(\.agentWindowIsFocused, focus.isFocused)
                .environment(\.windowIsPresentationVisible, focus.isPresentationVisible)
                .environment(\.agentTranscriptProbeWindowID, windowID)
                .onPreferenceChange(AgentToolCardRenderStatePreferenceKey.self) { states in
                    MainActor.assumeIsolated { toolCards.states = states }
                }
        }
    }

    @MainActor
    private final class FocusFlag: ObservableObject {
        @Published var isFocused = false
        @Published var isPresentationVisible = true
    }

    @MainActor
    private final class ToolCardStates {
        private(set) var changes = 0
        var states: [UUID: AgentToolCardRenderState] = [:] {
            didSet { changes += 1 }
        }
    }

    @MainActor
    private final class CallLog {
        private(set) var entries: [String] = []

        func record(_ entry: String) {
            entries.append(entry)
        }
    }

    @MainActor
    private final class PublicationCounter {
        private(set) var count = 0
        private var cancellable: AnyCancellable?

        init(_ store: AgentTranscriptUIStore) {
            cancellable = store.objectWillChange.sink { [weak self] _ in
                MainActor.assumeIsolated { self?.count += 1 }
            }
        }
    }

    /// Counts bubble bodies and native text-view updates per row, records which blocks the detail view
    /// builds, and remembers each row's latest runtime-footer status and native content replacement.
    /// Native views are attributed to rows when they first report with a row scope.
    @MainActor
    private final class RenderRecorder {
        private final class Witness {
            weak var view: CodeBlockTextView?
            let rowID: UUID

            init(view: CodeBlockTextView, rowID: UUID) {
                self.view = view
                self.rowID = rowID
            }
        }

        private(set) var serial = 0
        private(set) var bodies: [UUID: Int] = [:]
        private(set) var builtBlockIDs: Set<String> = []
        private(set) var nativeUpdates: [UUID: Int] = [:]
        private(set) var nativeReplacementTimes: [UUID: TimeInterval] = [:]
        private(set) var footerTexts: [UUID: String] = [:]
        private var witnesses: [ObjectIdentifier: Witness] = [:]

        func receive(_ event: AgentTranscriptTailRenderProbe.Event) {
            serial &+= 1
            switch event {
            case let .block(id):
                builtBlockIDs.insert(id)
            case let .body(id, _):
                bodies[id, default: 0] += 1
            case let .footer(id?, text):
                footerTexts[id] = text
            case let .native(boundary, scope, view):
                let key = ObjectIdentifier(view)
                if let scope {
                    witnesses[key] = Witness(view: view, rowID: scope)
                }
                guard let witness = witnesses[key], witness.view === view else { return }
                switch boundary {
                case .update:
                    nativeUpdates[witness.rowID, default: 0] += 1
                case .replacement:
                    nativeReplacementTimes[witness.rowID] = ProcessInfo.processInfo.systemUptime
                case .make, .size, .ensureLayout, .draw:
                    break
                }
            case .footer(nil, _), .markdownCompile:
                break
            }
        }

        func resetCounts() {
            bodies = [:]
            builtBlockIDs = []
            nativeUpdates = [:]
        }

        func attachedViews(for rowID: UUID, in window: NSWindow) -> [CodeBlockTextView] {
            witnesses.values.compactMap { witness in
                guard witness.rowID == rowID, let view = witness.view, view.window === window else { return nil }
                return view
            }
        }
    }

    private extension CodeBlockTextView {
        var firstFontSize: CGFloat? {
            guard let storage = textStorage, storage.length > 0 else { return nil }
            return (storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize
        }
    }

    private extension AgentTranscriptPresentationSnapshot {
        /// A copy at the next revision whose metadata also marks `itemID` as a recent assistant row.
        func addingRecentAssistant(_ itemID: UUID) -> AgentTranscriptPresentationSnapshot {
            nextRevision(
                visibleBlocks: visibleBlocks,
                visibleRows: visibleRows,
                recentAssistantItemIDs: metadata.recentAssistantItemIDs.union([itemID])
            )
        }

        /// A copy at the next revision with `item` in place of the visible row that has its ID.
        func replacingRow(_ item: AgentChatItem) -> AgentTranscriptPresentationSnapshot {
            func replacing(_ rows: [AgentChatItem]) -> [AgentChatItem] {
                rows.map { $0.id == item.id ? item : $0 }
            }
            let blocks = visibleBlocks.map { block in
                AgentTranscriptRenderBlock(
                    id: block.id,
                    kind: block.kind,
                    turnID: block.turnID,
                    spanID: block.spanID,
                    retentionTier: block.retentionTier,
                    rows: replacing(block.rows),
                    isArchived: block.isArchived,
                    primaryAnchor: block.primaryAnchor,
                    anchorActivityID: block.anchorActivityID,
                    activityIDs: block.activityIDs,
                    clusterSummary: block.clusterSummary,
                    groupedHistory: block.groupedHistory,
                    collapsedHistoryRange: block.collapsedHistoryRange,
                    defaultPresentation: block.defaultPresentation
                )
            }
            return nextRevision(
                visibleBlocks: blocks,
                visibleRows: replacing(visibleRows),
                recentAssistantItemIDs: metadata.recentAssistantItemIDs
            )
        }

        private func nextRevision(
            visibleBlocks: [AgentTranscriptRenderBlock],
            visibleRows: [AgentChatItem],
            recentAssistantItemIDs: Set<UUID>
        ) -> AgentTranscriptPresentationSnapshot {
            AgentTranscriptPresentationSnapshot(
                tabID: tabID,
                revision: revision + 1,
                visibleBlocks: visibleBlocks,
                workingBlocks: workingBlocks,
                visibleRows: visibleRows,
                workingRows: workingRows,
                rowAnchorIndex: rowAnchorIndex,
                anchorBlockIndex: anchorBlockIndex,
                archivedHistoryState: archivedHistoryState,
                isCompressedHistoryRevealed: isCompressedHistoryRevealed,
                isTranscriptWindowExpanded: isTranscriptWindowExpanded,
                isWindowCappedWhileActive: isWindowCappedWhileActive,
                bindingsHydrated: bindingsHydrated,
                hydratedPersistentBinding: hydratedPersistentBinding,
                hydratedBindingTransitionGeneration: hydratedBindingTransitionGeneration,
                performanceSnapshot: performanceSnapshot,
                metadata: AgentTranscriptPresentationMetadata(
                    latestUserMessageID: metadata.latestUserMessageID,
                    latestTurnID: metadata.latestTurnID,
                    dynamicSummaryLockTargetTurnID: metadata.dynamicSummaryLockTargetTurnID,
                    recentAssistantItemIDs: recentAssistantItemIDs,
                    activeContextBuilderCallItemID: metadata.activeContextBuilderCallItemID,
                    activeContextBuilderResultItemID: metadata.activeContextBuilderResultItemID,
                    mostRecentEditItemID: metadata.mostRecentEditItemID
                ),
                rawToolResultPayloadRenderRevisionByItemID: rawToolResultPayloadRenderRevisionByItemID
            )
        }
    }
#endif
