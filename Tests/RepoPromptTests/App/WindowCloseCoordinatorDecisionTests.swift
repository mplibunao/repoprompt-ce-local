import AppKit
@testable import RepoPromptApp
import XCTest

final class WindowPresentationVisibilityPolicyTests: XCTestCase {
    func testPresentationRequiresEveryOnScreenCondition() {
        let cases: [(name: String, visible: Bool, minimized: Bool, unoccluded: Bool, hidden: Bool, expected: Bool)] = [
            ("on screen", true, false, true, false, true),
            ("not visible", false, false, true, false, false),
            ("miniaturized", true, true, true, false, false),
            ("occluded", true, false, false, false, false),
            ("app hidden", true, false, true, true, false)
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowPresentationVisibility.isVisible(
                    windowIsVisible: testCase.visible,
                    isMiniaturized: testCase.minimized,
                    occlusionIsVisible: testCase.unoccluded,
                    appIsHidden: testCase.hidden
                ),
                testCase.expected,
                testCase.name
            )
        }
    }
}

@MainActor
final class WindowCloseCoordinatorPolicyTests: XCTestCase {
    func testTerminationAndAuthorizationAllowDespiteOtherwiseBlockingImpact() {
        let otherwiseBlockingSnapshot = makeSnapshot(
            activeItems: [activity(id: "workspace-session", count: 1, singular: "active workspace session", plural: "active workspace sessions")],
            mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, activeExecutionCount: 1, hasIdleLiveConnections: true)
        )
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, authorization: WindowCloseAuthorization?)] = [
            (
                "termination",
                makeSnapshot(
                    isTerminating: true,
                    activeItems: otherwiseBlockingSnapshot.activeItems,
                    mcp: otherwiseBlockingSnapshot.mcp
                ),
                nil
            ),
            ("user confirmation", otherwiseBlockingSnapshot, .userConfirmed),
            ("workspace deletion", otherwiseBlockingSnapshot, .workspaceDelete),
            ("system", otherwiseBlockingSnapshot, .system)
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(
                    snapshot: testCase.snapshot,
                    authorization: testCase.authorization,
                    readOnlyEdits: [UUID(): "Draft"]
                ),
                .allow,
                testCase.name
            )
        }
    }

    func testConfirmationListsOnlyActiveWorkInOrder() {
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, expected: WindowCloseDecision)] = [
            (
                "workspace activity",
                makeSnapshot(activeItems: [activity(id: "workspace-session", count: 1, singular: "active workspace session", plural: "active workspace sessions")]),
                .confirm(activeWorkConfirmation("1 active workspace session"))
            ),
            (
                "zero count is ignored",
                makeSnapshot(activeItems: [activity(id: "workspace-session", count: 0, singular: "active workspace session", plural: "active workspace sessions")]),
                .allow
            ),
            (
                "MCP execution prompts even with idle connections",
                makeSnapshot(
                    mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, activeExecutionCount: 1, hasIdleLiveConnections: true)
                ),
                .confirm(activeWorkConfirmation("1 active MCP tool execution"))
            ),
            (
                "mixed activity is sorted and pluralized",
                makeSnapshot(
                    activeItems: [
                        activity(id: "z-search", count: 2, singular: "active search", plural: "active searches"),
                        activity(id: "a-session", count: 1, singular: "active agent session", plural: "active agent sessions")
                    ],
                    mcp: mcp(activeExecutionCount: 3)
                ),
                .confirm(activeWorkConfirmation("1 active agent session and 3 active MCP tool executions and 2 active searches"))
            )
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: testCase.snapshot, authorization: nil, readOnlyEdits: [:]),
                testCase.expected,
                testCase.name
            )
        }
    }

    func testConfirmationNamesReadOnlyWorkspacesWithEdits() {
        let running = activity(id: "a-session", count: 1, singular: "active agent session", plural: "active agent sessions")
        let advice = "Closing this window may lose unsaved edits. Cancel and copy them first."
        let cases: [(names: [String], activeItems: [WindowCloseActivityItem], message: String, button: String)] = [
            (["Draft"], [], "Draft is read-only. \(advice)", "Close Anyway"),
            (["Notes", "Draft"], [], "Draft and Notes are read-only. \(advice)", "Close Anyway"),
            (["Notes", "Draft", "Draft"], [], "Draft, Draft, and Notes are read-only. \(advice)", "Close Anyway"),
            (
                ["Draft"],
                [running],
                "Closing this window will terminate 1 active agent session. Draft is read-only. \(advice)",
                "Close and End Sessions"
            )
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(
                    snapshot: makeSnapshot(activeItems: testCase.activeItems),
                    authorization: nil,
                    readOnlyEdits: Dictionary(uniqueKeysWithValues: testCase.names.map { (UUID(), $0) })
                ),
                .confirm(WindowCloseConfirmation(
                    title: "Close Window?",
                    message: testCase.message,
                    confirmButtonTitle: testCase.button
                )),
                testCase.message
            )
        }
    }

    func testMCPClientsAloneAndOrdinaryCloseAllow() {
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, expected: WindowCloseDecision)] = [
            ("tools enabled without connections", makeSnapshot(mcp: mcp(toolsEnabled: true)), .allow),
            (
                "tools enabled with idle connections",
                makeSnapshot(mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, hasIdleLiveConnections: true)),
                .allow
            ),
            ("idle MCP connection alone", makeSnapshot(mcp: mcp(liveConnectionCount: 1, hasIdleLiveConnections: true)), .allow),
            ("ordinary close", makeSnapshot(), .allow)
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: testCase.snapshot, authorization: nil, readOnlyEdits: [:]),
                testCase.expected,
                testCase.name
            )
        }
    }

    func testConfirmationAlertMarksConfirmDestructiveWithoutReturnKey() {
        _ = NSApplication.shared
        let confirmation = activeWorkConfirmation("1 active agent session")
        let alert = WindowCloseCoordinator.makeConfirmationAlert(for: confirmation)

        XCTAssertFalse(alert.window.preventsApplicationTerminationWhenModal, "The sheet must allow a quit")
        XCTAssertEqual(alert.messageText, "Close Window?")
        XCTAssertEqual(
            alert.informativeText,
            "Closing this window will terminate 1 active agent session. Do you want to continue?"
        )
        XCTAssertEqual(alert.buttons.count, 2)
        guard alert.buttons.count == 2 else { return }

        let confirmButton = alert.buttons[0]
        let cancelButton = alert.buttons[1]
        XCTAssertEqual(confirmButton.title, "Close and End Sessions")
        XCTAssertTrue(confirmButton.hasDestructiveAction, "Confirm button must be marked destructive")
        XCTAssertEqual(confirmButton.keyEquivalent, "", "Return must not trigger destructive close")
        XCTAssertEqual(cancelButton.title, "Cancel")
        XCTAssertEqual(cancelButton.keyEquivalent, "\u{1b}", "Escape must trigger Cancel")
    }

    #if DEBUG
        func testCloseAsksAfterSubmissionBeforeTheAgentStarts() async {
            _ = NSApplication.shared
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

            let state = WindowState()
            let window = makeTestWindow()
            state.attachWindow(window)
            var prompt: WindowCloseConfirmation?
            state.closeCoordinator.presentConfirmation = { confirmation, _, _ in
                prompt = confirmation
                return nil
            }

            let agent = state.agentModeViewModel
            agent.test_agentAvailabilityForRunOverride = { _ in true }
            let session = startupTestCodexSession()
            agent.test_installLiveSession(session)
            XCTAssertEqual(agent.submitUserTurn(text: "Check the diff", tabID: session.tabID), .submitted)
            XCTAssertTrue(session.hasPendingStartup)
            XCTAssertFalse(agent.tabsWithActiveAgentRun.contains(session.tabID))
            XCTAssertEqual(
                state.workspaceManager.activeSessionSnapshot().items.map { $0.formattedCount() },
                ["1 active agent session"],
                "Switching before startup must ask"
            )

            window.performClose(nil)
            XCTAssertEqual(prompt, activeWorkConfirmation("1 active agent session"), "Closing before startup must ask")
            XCTAssertFalse(state.isClosing)

            if let task = session.invalidatePendingStartup(.superseded)?.task {
                await startupTestJoinBounded(task)
            }
            state.attachWindow(nil)
            await state.tearDown()
            window.close()
        }

        func testFirstSendCountsOnceWhileCreatingItsWorktree() async throws {
            let state = WindowState()
            let agent = state.agentModeViewModel
            let source = startupTestCodexSession()
            let destination = startupTestCodexSession()
            agent.test_installLiveSession(source)
            agent.test_installLiveSession(destination)
            source.pendingInitialStartLocation = .newWorktree

            var snapshot: WindowCloseImpactSnapshot?
            await agent.submitUserTurnCreatingSessionIfNeeded(text: "Check the diff", sourceTabID: source.tabID) {
                destination.isPreparingInitialWorktree = true
                snapshot = state.makeCloseImpactSnapshot()
                XCTAssertEqual(
                    state.workspaceManager.activeSessionSnapshot().items.map { $0.formattedCount() },
                    ["1 active agent session"],
                    "Switching during worktree creation must count the send once"
                )
                await state.workspaceManager.cancelActiveSessions()
                XCTAssertFalse(source.isComposerSubmissionInFlight, "The switch must withdraw the send before the worktree is ready")
                destination.isPreparingInitialWorktree = false
                return nil
            }
            await state.tearDown()

            let impact = try XCTUnwrap(snapshot)
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: impact, authorization: nil, readOnlyEdits: [:]),
                .confirm(activeWorkConfirmation("1 active agent session")),
                "Creating one worktree for two tabs must count once"
            )
        }
    #endif

    func testRealWindowCloseAsksBeforeEndingRunningWork() async {
        _ = NSApplication.shared
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

        let manager = WindowStatesManager.shared
        let busyState = WindowState()
        let idleState = WindowState()
        let authorizedState = WindowState()
        let states = [busyState, idleState, authorizedState]
        for state in states {
            manager.registerWindowState(state)
        }

        let busyWindow = makeTestWindow()
        let idleWindow = makeTestWindow()
        let authorizedWindow = makeTestWindow()
        let busyDelegate = RecordingCloseDelegate()
        let idleDelegate = RecordingCloseDelegate()
        let authorizedDelegate = RecordingCloseDelegate()
        busyWindow.delegate = busyDelegate
        idleWindow.delegate = idleDelegate
        authorizedWindow.delegate = authorizedDelegate

        busyState.attachWindow(busyWindow)
        idleState.attachWindow(idleWindow)
        authorizedState.attachWindow(authorizedWindow)

        var busyPresentations: [(confirmation: WindowCloseConfirmation, complete: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        var idlePresentations: [WindowCloseConfirmation] = []
        var authorizedPresentations: [WindowCloseConfirmation] = []

        busyState.closeCoordinator.presentConfirmation = { confirmation, _, complete in
            busyPresentations.append((confirmation, complete))
            return nil
        }
        idleState.closeCoordinator.presentConfirmation = { confirmation, _, _ in
            idlePresentations.append(confirmation)
            return nil
        }
        authorizedState.closeCoordinator.presentConfirmation = { confirmation, _, _ in
            authorizedPresentations.append(confirmation)
            return nil
        }

        let busyTabID = UUID()
        let authorizedTabID = UUID()
        busyState.agentModeViewModel.setAgentRunActive(busyTabID, isActive: true)
        authorizedState.agentModeViewModel.setAgentRunActive(authorizedTabID, isActive: true)

        idleWindow.performClose(nil)
        XCTAssertTrue(idlePresentations.isEmpty, "Closing an idle window must not ask")
        XCTAssertTrue(idleState.isClosing, "Idle window should begin closing")
        XCTAssertTrue(idleDelegate.didClose, "Idle window should close")
        XCTAssertFalse(busyState.isClosing, "Closing idle window must not affect busy window")
        XCTAssertTrue(busyState.agentModeViewModel.tabsWithActiveAgentRun.contains(busyTabID))

        busyWindow.refusesClose = true
        busyState.requestClose(authorization: .workspaceDelete)
        busyWindow.refusesClose = false

        busyWindow.performClose(nil)
        XCTAssertEqual(busyPresentations.count, 1, "Closing a window with a running agent must present confirmation")
        XCTAssertEqual(busyPresentations.first?.confirmation, activeWorkConfirmation("1 active agent session"))
        XCTAssertFalse(busyState.isClosing, "Busy window must stay open while confirmation is pending")
        XCTAssertFalse(busyDelegate.didClose, "Busy window must not close before user confirms")
        XCTAssertTrue(busyState.agentModeViewModel.tabsWithActiveAgentRun.contains(busyTabID))

        busyWindow.performClose(nil)
        XCTAssertEqual(busyPresentations.count, 1, "Pending confirmation must suppress duplicate prompts")

        if let first = busyPresentations.first {
            first.complete(.alertSecondButtonReturn)
            XCTAssertFalse(busyState.isClosing, "Cancelling must keep window open")
            XCTAssertFalse(busyDelegate.didClose, "Cancelling must not close window")
            XCTAssertTrue(busyState.agentModeViewModel.tabsWithActiveAgentRun.contains(busyTabID))

            busyWindow.performClose(nil)
            XCTAssertEqual(busyPresentations.count, 2, "Closing again after Cancel must ask again")
            if busyPresentations.count == 2 {
                busyPresentations[1].complete(.alertFirstButtonReturn)
                XCTAssertEqual(busyPresentations.count, 2, "Confirmed close must not re-prompt")
                XCTAssertTrue(busyState.isClosing, "Confirmed close must close window")
                XCTAssertTrue(busyDelegate.didClose, "Confirmed close must deliver windowWillClose")
            }
        }

        authorizedState.requestClose(authorization: .workspaceDelete)
        XCTAssertTrue(authorizedPresentations.isEmpty, "Authorized close must not ask")
        XCTAssertTrue(authorizedState.isClosing, "Authorized close must close window")
        XCTAssertTrue(authorizedDelegate.didClose, "Authorized close must deliver windowWillClose")

        busyState.agentModeViewModel.setAgentRunActive(busyTabID, isActive: false)
        authorizedState.agentModeViewModel.setAgentRunActive(authorizedTabID, isActive: false)
        for (state, window) in zip(states, [busyWindow, idleWindow, authorizedWindow]) {
            state.attachWindow(nil)
            manager.unregisterWindowState(state)
            await state.tearDown()
            window.close()
        }
    }

    /// AppKit ends the sheet with `.abort` as soon as the user quits, before it asks the app about the quit. The test
    /// sends that answer itself, and the run loop's modal and default modes stand in for the open quit question and for
    /// the time after it.
    func testACanceledQuitBringsTheCloseQuestionBack() {
        _ = NSApplication.shared
        let state = MCPWindowTestSupport.makeWindowWithoutAutoStart()
        let window = makeTestWindow()
        state.attachWindow(window)
        addTeardownBlock { @MainActor in
            state.attachWindow(nil)
            await state.tearDown()
            window.close()
        }
        var questions: [(confirmation: WindowCloseConfirmation, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        state.closeCoordinator.presentConfirmation = { confirmation, _, answer in
            questions.append((confirmation, answer))
            return nil
        }
        let runs = [UUID(), UUID()]
        let agent = state.agentModeViewModel
        agent.setAgentRunActive(runs[0], isActive: true)
        window.performClose(nil)

        questions.last?.answer(.abort)
        agent.setAgentRunActive(runs[1], isActive: true)
        RunLoop.main.run(mode: .modalPanel, before: Date())
        XCTAssertEqual(questions.count, 1, "while the quit question is open")
        RunLoop.main.run(mode: .default, before: Date())
        XCTAssertEqual(
            questions.map(\.confirmation),
            [activeWorkConfirmation("1 active agent session"), activeWorkConfirmation("2 active agent sessions")]
        )

        questions.last?.answer(.abort)
        runs.forEach { agent.setAgentRunActive($0, isActive: false) }
        RunLoop.main.run(mode: .default, before: Date())
        XCTAssertEqual(questions.count, 2, "with nothing at risk anymore")
        XCTAssertFalse(state.isClosing, "A canceled quit must not close the window.")

        agent.setAgentRunActive(runs[0], isActive: true)
        window.performClose(nil)
        questions.last?.answer(.abort)
        state.requestClose(authorization: .workspaceDelete)
        RunLoop.main.run(mode: .default, before: Date())
        XCTAssertEqual(questions.count, 3, "after the window closed")
    }

    private func makeTestWindow() -> CloseTestWindow {
        let window = CloseTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func activity(id: String, count: Int, singular: String, plural: String) -> WindowCloseActivityItem {
        WindowCloseActivityItem(id: id, count: count, singularLabel: singular, pluralLabel: plural)
    }

    private func makeSnapshot(
        isTerminating: Bool = false,
        activeItems: [WindowCloseActivityItem] = [],
        mcp: WindowMCPCloseSafetyState = .inactive
    ) -> WindowCloseImpactSnapshot {
        WindowCloseImpactSnapshot(
            isTerminating: isTerminating,
            activeItems: activeItems,
            mcp: mcp
        )
    }

    private func mcp(
        toolsEnabled: Bool = false,
        liveConnectionCount: Int = 0,
        activeExecutionCount: Int = 0,
        hasIdleLiveConnections: Bool = false
    ) -> WindowMCPCloseSafetyState {
        WindowMCPCloseSafetyState(
            toolsEnabled: toolsEnabled,
            liveConnectionCount: liveConnectionCount,
            activeExecutionCount: activeExecutionCount,
            hasIdleLiveConnections: hasIdleLiveConnections,
            activeToolName: nil
        )
    }

    private func activeWorkConfirmation(_ summary: String) -> WindowCloseConfirmation {
        WindowCloseConfirmation(
            title: "Close Window?",
            message: "Closing this window will terminate \(summary). Do you want to continue?",
            confirmButtonTitle: "Close and End Sessions"
        )
    }
}

private final class CloseTestWindow: NSWindow {
    var refusesClose = false

    override func performClose(_ sender: Any?) {
        if !refusesClose {
            super.performClose(sender)
        }
    }
}

private final class RecordingCloseDelegate: NSObject, NSWindowDelegate {
    private(set) var didClose = false

    func windowWillClose(_ notification: Notification) {
        didClose = true
    }
}
