#if DEBUG
    import AppKit
    @testable import RepoPromptApp
    import SwiftUI
    import XCTest

    @MainActor
    final class AgentSidebarRenderingTests: XCTestCase {
        private var previousPerfOverride: Bool?

        override func setUp() async throws {
            try await super.setUp()
            _ = NSApplication.shared
            previousPerfOverride = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            AgentSidebarRowRenderProbe.onActiveRowBody = nil
        }

        override func tearDown() async throws {
            AgentSidebarRowRenderProbe.onActiveRowBody = nil
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previousPerfOverride)
            try await super.tearDown()
        }

        func testSingleTitleChangeRedrawsOneRowAndUnrelatedPromptPublishRedrawsNone() async throws {
            let fixture = Fixture(chatCount: 40)
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            let listBodiesAtStart = Self.perfCounter("ui.body.agentSessionsList")
            let parentTracker = ParentBodyTracker()
            var renderedModels: [AgentSidebarRowModel] = []
            AgentSidebarRowRenderProbe.onActiveRowBody = { model in
                renderedModels.append(model)
            }

            let host = NSHostingView(
                rootView: HostedSidebarListParent(
                    agentModeVM: fixture.viewModel,
                    sidebarUI: fixture.viewModel.ui.sessionSidebar,
                    promptManager: fixture.prompt,
                    parentTracker: parentTracker
                )
            )
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 2400)
            host.layoutSubtreeIfNeeded()

            try await waitUntil(in: host, label: "all 40 rows render initially") {
                Set(renderedModels.map(\.tabID)).count == 40
            }
            try await waitForQuiet(in: host) { renderedModels.count }
            XCTAssertEqual(Set(renderedModels.map(\.tabID)).count, 40)

            // 1. Renaming one chat redraws only that row.
            let targetIndex = 20
            let targetTabID = fixture.workspace.composeTabs[targetIndex].id
            let renamedTitle = "Chat 20 Renamed"
            renderedModels.removeAll()

            fixture.renameChat(at: targetIndex, to: renamedTitle)
            try await waitUntil(in: host, label: "renamed row redraws with new title") {
                renderedModels.contains { $0.tabID == targetTabID && $0.title == renamedTitle }
            }
            try await waitForQuiet(in: host) { renderedModels.count }

            XCTAssertEqual(
                Set(renderedModels.map(\.tabID)),
                [targetTabID],
                "Renaming one chat must redraw only that row"
            )

            // 2. An unrelated PromptViewModel publish redraws the observing parent but zero list/row bodies.
            renderedModels.removeAll()
            let parentBodiesBefore = parentTracker.bodyCount
            let listBodiesBefore = Self.perfCounter("ui.body.agentSessionsList")
            XCTAssertGreaterThan(listBodiesBefore, listBodiesAtStart, "The list body counter must record the initial layout")

            fixture.prompt.promptText = "Unrelated prompt edit"
            try await waitUntil(in: host, label: "observing parent receives unrelated prompt publish") {
                parentTracker.bodyCount > parentBodiesBefore
            }
            try await waitForQuiet(in: host) { parentTracker.bodyCount + renderedModels.count }

            XCTAssertTrue(
                renderedModels.isEmpty,
                "An unrelated PromptViewModel publish must redraw zero sidebar rows"
            )
            XCTAssertEqual(
                Self.perfCounter("ui.body.agentSessionsList") - listBodiesBefore,
                0,
                "An unrelated PromptViewModel publish must not redraw AgentModeSessionsListView"
            )
        }

        func testShiftClickUsesLatestRenderedOrderWhenRowModelIsUnchanged() {
            let fixture = Fixture(chatCount: 3)
            let workspaceID = fixture.workspace.id
            let tabA = fixture.workspace.composeTabs[0].id
            let tabB = fixture.workspace.composeTabs[1].id
            let tabC = fixture.workspace.composeTabs[2].id
            let idA = AgentSidebarSelectionIdentity.active(tabID: tabA)
            let idB = AgentSidebarSelectionIdentity.active(tabID: tabB)
            let idC = AgentSidebarSelectionIdentity.active(tabID: tabC)

            let actions = AgentSidebarRowActions()
            actions.bind(agentModeVM: fixture.viewModel, promptManager: fixture.prompt)
            actions.updateRenderedSelectionOrder([idA, idB, idC])

            func row(_ tabID: UUID, title: String) -> AgentSessionRow {
                let model = AgentSidebarRowModel.active(
                    session: Self.sidebarSession(tabID: tabID, title: title, activityDate: Date()),
                    workspaceID: workspaceID,
                    isActive: tabID == tabA,
                    runState: .idle,
                    attentionRunState: nil,
                    selectionState: fixture.viewModel.ui.sessionSidebar.selectionState
                )
                return AgentSidebarActiveRow(model: model, actions: actions).body
            }

            XCTAssertEqual(row(tabA, title: "A").onSelectionGesture(.toggle), .selectionChanged)
            XCTAssertEqual(fixture.viewModel.ui.sessionSidebar.selectionState.selectedIdentities, [idA])

            // Keep the actual gesture closure SwiftUI would reuse when C moves ahead of B.
            let shiftClick = row(tabC, title: "C").onSelectionGesture
            actions.updateRenderedSelectionOrder([idA, idC, idB])
            XCTAssertEqual(shiftClick(.range), .selectionChanged)
            XCTAssertEqual(
                fixture.viewModel.ui.sessionSidebar.selectionState.selectedIdentities,
                [idA, idC],
                "Shift-clicking a skipped row must select using the current on-screen order"
            )
        }

        func testRowViewStateSurvivesReorderAndSectionFirstRowChange() throws {
            let now = Date(timeIntervalSince1970: 1_760_000_000)
            let tab0 = UUID()
            let tab1 = UUID()
            let tab2 = UUID()

            let initialRows = [
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: now.addingTimeInterval(-10)),
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20)),
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: now.addingTimeInterval(-30))
            ]
            let initialSections = AgentSidebarDateSectionBuilder.activeSections(for: initialRows, now: now)

            let host = NSHostingView(rootView: KeyedRowStateProbeList(sections: initialSections))
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            host.layoutSubtreeIfNeeded()

            let row1View = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            row1View.inFlightPressTabID = tab1
            let row1Identity = ObjectIdentifier(row1View)

            // 1. Row 2 moves past Row 1 and replaces Row 0 as the Today section's first row.
            let reorderedRows = [
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: now.addingTimeInterval(-5)),
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: now.addingTimeInterval(-10)),
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20))
            ]
            let reorderedSections = AgentSidebarDateSectionBuilder.activeSections(for: reorderedRows, now: now)
            host.rootView = KeyedRowStateProbeList(sections: reorderedSections)
            host.layoutSubtreeIfNeeded()

            let afterReorderView = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            XCTAssertEqual(
                ObjectIdentifier(afterReorderView),
                row1Identity,
                "Row view instance must survive another chat moving past it and changing the section's first row"
            )
            XCTAssertEqual(afterReorderView.inFlightPressTabID, tab1)

            // 2. Row 1 becomes the section's first row (its header flips from hidden to shown).
            let yesterday = now.addingTimeInterval(-86400)
            let promotedRows = [
                Self.sidebarSession(tabID: tab1, title: "Row 1", activityDate: now.addingTimeInterval(-20)),
                Self.sidebarSession(tabID: tab2, title: "Row 2", activityDate: yesterday),
                Self.sidebarSession(tabID: tab0, title: "Row 0", activityDate: yesterday.addingTimeInterval(-10))
            ]
            let promotedSections = AgentSidebarDateSectionBuilder.activeSections(for: promotedRows, now: now)
            host.rootView = KeyedRowStateProbeList(sections: promotedSections)
            host.layoutSubtreeIfNeeded()

            let afterHeaderFlipView = try XCTUnwrap(Self.probeView(for: tab1, in: host))
            XCTAssertEqual(
                ObjectIdentifier(afterHeaderFlipView),
                row1Identity,
                "Row view instance must survive becoming the first row of its date section"
            )
            XCTAssertEqual(afterHeaderFlipView.inFlightPressTabID, tab1)
        }

        // MARK: - Fixture & helpers

        @MainActor
        private final class Fixture {
            let viewModel: AgentModeViewModel
            let manager: WorkspaceManagerViewModel
            let prompt: PromptViewModel
            var workspace: WorkspaceModel

            init(chatCount: Int) {
                let fileManager = WorkspaceFilesViewModel()
                let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
                let apiSettings = APISettingsViewModel(
                    aiQueriesService: AIQueriesService(keyManager: keyManager),
                    keyManager: keyManager,
                    loadStoredDataOnInit: false
                )
                let prompt = PromptViewModel(
                    fileManager: fileManager,
                    apiSettingsViewModel: apiSettings,
                    windowID: -1,
                    settingsManager: WindowSettingsManager(windowID: -1)
                )
                let manager = WorkspaceManagerViewModel(
                    fileManager: fileManager,
                    promptViewModel: prompt,
                    performInitialWorkspaceActivation: false
                )
                let viewModel = AgentModeViewModel(codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Sidebar rendering tests must not start a Codex session")
                })

                let now = Date()
                var tabs: [ComposeTabState] = []
                var entries: [UUID: AgentSessionIndexEntry] = [:]
                tabs.reserveCapacity(chatCount)
                entries.reserveCapacity(chatCount)

                for index in 0 ..< chatCount {
                    let sessionID = UUID()
                    let timestamp = now.addingTimeInterval(-Double(index * 10))
                    var tab = ComposeTabState(name: "Chat \(index)", activeAgentSessionID: sessionID)
                    tab.lastModified = timestamp
                    tabs.append(tab)
                    entries[sessionID] = AgentSessionIndexEntry(
                        id: sessionID,
                        tabID: tab.id,
                        name: "Chat \(index)",
                        lastUserMessageAt: timestamp,
                        savedAt: timestamp,
                        lastRunStateRaw: AgentSessionRunState.idle.rawValue,
                        itemCount: 1,
                        agentKindRaw: nil,
                        agentModelRaw: nil,
                        agentReasoningEffortRaw: nil,
                        autoEditEnabled: false,
                        parentSessionID: nil,
                        hasUnknownConversationContent: false,
                        isMCPOriginated: false,
                        worktreeBindingSummaries: [],
                        activeWorktreeMergeSummaries: []
                    )
                }

                let workspace = WorkspaceModel(
                    name: "Sidebar rendering",
                    repoPaths: [],
                    ephemeralFlag: true,
                    composeTabs: tabs,
                    activeComposeTabID: tabs.first?.id
                )
                manager.workspaces = [workspace]
                manager.activeWorkspace = workspace
                viewModel.workspaceManager = manager

                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
                viewModel.test_installSessionIndexSnapshot(
                    entries,
                    owner: owner,
                    latestOwner: owner,
                    activeWorkspace: workspace
                )

                for _ in 0 ..< chatCount {
                    guard viewModel.ui.sessionSidebar.snapshot.visibleSessionCount < chatCount else { break }
                    viewModel.showMoreSidebarSessions()
                }
                prompt.loadComposeTabsFromWorkspace(workspace)
                viewModel.syncSidebarUIState(refresh: true, reason: .sessionList, sidebarTabs: workspace.composeTabs)

                self.viewModel = viewModel
                self.manager = manager
                self.prompt = prompt
                self.workspace = workspace
            }

            func renameChat(at index: Int, to newName: String) {
                workspace.composeTabs[index].name = newName
                manager.workspaces[0] = workspace
                manager.activeWorkspace = workspace
                prompt.loadComposeTabsFromWorkspace(workspace)
                viewModel.syncSidebarUIState(refresh: true, reason: .sessionName, sidebarTabs: workspace.composeTabs)
            }
        }

        private static func sidebarSession(
            tabID: UUID,
            title: String,
            activityDate: Date
        ) -> AgentModeViewModel.SidebarSession {
            AgentModeViewModel.SidebarSession(
                id: tabID,
                tabID: tabID,
                title: title,
                lastUserMessageAt: activityDate,
                activityDate: activityDate,
                isPinned: false,
                sessionID: tabID,
                parentSessionID: nil,
                depth: 0,
                isMCPControlled: false
            )
        }

        private static func perfCounter(_ name: String) -> Int {
            let counters = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int]
            return counters?[name] ?? 0
        }

        private static func probeView(for tabID: UUID, in root: NSView) -> RowLifetimeProbeNSView? {
            if let probe = root as? RowLifetimeProbeNSView, probe.tabID == tabID {
                return probe
            }
            for subview in root.subviews {
                if let match = probeView(for: tabID, in: subview) {
                    return match
                }
            }
            return nil
        }

        private func waitUntil(
            in host: NSView,
            timeout: TimeInterval = 5,
            label: String,
            _ condition: () -> Bool
        ) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                host.layoutSubtreeIfNeeded()
                if condition() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting until \(label)")
        }

        private func waitForQuiet(
            in host: NSView,
            timeout: TimeInterval = 2,
            quietDuration: TimeInterval = 0.12,
            events: () -> Int
        ) async throws {
            var lastCount = events()
            var lastChange = ProcessInfo.processInfo.systemUptime
            let deadline = lastChange + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                host.layoutSubtreeIfNeeded()
                let now = ProcessInfo.processInfo.systemUptime
                let current = events()
                if current != lastCount {
                    lastCount = current
                    lastChange = now
                } else if now - lastChange >= quietDuration {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("The sidebar kept redrawing for the entire observation period")
        }
    }

    @MainActor
    private final class ParentBodyTracker {
        var bodyCount = 0
    }

    /// Mirrors `AgentModeSessionsSidebarView`: observes `PromptViewModel` and hosts
    /// `AgentModeSessionsListView(...).equatable()`.
    private struct HostedSidebarListParent: View {
        let agentModeVM: AgentModeViewModel
        let sidebarUI: AgentSessionSidebarUIStore
        @ObservedObject var promptManager: PromptViewModel
        let parentTracker: ParentBodyTracker

        var body: some View {
            let _ = parentTracker.bodyCount += 1
            let _ = promptManager.promptText
            AgentModeSessionsListView(
                agentModeVM: agentModeVM,
                sidebarUI: sidebarUI,
                promptManager: promptManager,
                currentTabID: promptManager.activeComposeTabID,
                activeWorkspaceID: agentModeVM.workspaceManager?.activeWorkspaceID
            )
            .equatable()
        }
    }

    private struct KeyedRowStateProbeList: View {
        let sections: [AgentSidebarActiveDateSection]

        var body: some View {
            VStack(spacing: 2) {
                AgentSidebarKeyedRowList(
                    items: AgentSidebarDateSectionBuilder.renderedActiveRows(for: sections),
                    showsHeader: \.showsHeader,
                    headerTitle: \.headerTitle,
                    isFirstHeader: \.isFirstHeader
                ) { item in
                    RowLifetimeProbeRepresentable(tabID: item.session.tabID)
                }
            }
        }
    }

    private struct RowLifetimeProbeRepresentable: NSViewRepresentable {
        let tabID: UUID

        func makeNSView(context _: Context) -> RowLifetimeProbeNSView {
            let view = RowLifetimeProbeNSView()
            view.tabID = tabID
            return view
        }

        func updateNSView(_ view: RowLifetimeProbeNSView, context _: Context) {
            view.tabID = tabID
        }
    }

    private final class RowLifetimeProbeNSView: NSView {
        var tabID: UUID?
        var inFlightPressTabID: UUID?

        override var intrinsicContentSize: NSSize {
            NSSize(width: 280, height: 32)
        }
    }
#endif
