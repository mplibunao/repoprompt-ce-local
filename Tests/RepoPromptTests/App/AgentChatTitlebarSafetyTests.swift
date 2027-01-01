import AppKit
import Foundation
import MCP
@testable import RepoPromptApp
import XCTest

@MainActor
final class AgentChatTitlebarSafetyTests: XCTestCase {
    func testButtonPointerStandardAndAccessibilityActivationUseTargetAction() throws {
        let probe = ButtonActionProbe()
        let button = AgentChatOptionsButton()
        button.frame = NSRect(x: 0, y: 0, width: 26, height: 24)
        button.target = probe
        button.action = #selector(ButtonActionProbe.activate(_:))

        XCTAssertEqual(button.focusRingType, .exterior)
        XCTAssertEqual(button.focusRingMaskBounds, button.bounds)

        let pointerEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        button.mouseDown(with: pointerEvent)
        XCTAssertEqual(probe.senders.count, 1)
        XCTAssertTrue(probe.senders.last === button)

        button.performClick(nil)
        XCTAssertEqual(probe.senders.count, 2)
        XCTAssertTrue(probe.senders.last === button)

        _ = button.accessibilityPerformPress()
        XCTAssertEqual(probe.senders.count, 3)
        XCTAssertTrue(probe.senders.last === button)
    }

    func testMenuItemsCaptureImmutableRepresentedTarget() throws {
        let target = AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: UUID(),
            tabID: UUID(),
            agentSessionID: UUID(),
            tabName: "Captured"
        )
        let snapshot = AgentChatOptionsMenuSnapshot(target: target, isPinned: true)
        var invocations: [(String, AgentChatOptionsMenuTarget)] = []
        let menu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: snapshot,
            actions: AgentChatOptionsMenuActions(
                togglePin: { invocations.append(("pin", $0)) },
                rename: { invocations.append(("rename", $0)) },
                stash: { invocations.append(("stash", $0)) },
                copyHandoffPrompt: { invocations.append(("copy", $0)) },
                delete: { invocations.append(("delete", $0)) }
            )
        )

        XCTAssertEqual(menu.items.map(\.title), [
            "Unpin",
            "Rename",
            "Stash",
            "Handoff",
            "",
            "Delete"
        ])

        let unpinnedMenu = AgentChatOptionsMenuPresenter.makeMenu(
            snapshot: AgentChatOptionsMenuSnapshot(target: target, isPinned: false),
            actions: AgentChatOptionsMenuActions(
                togglePin: { _ in },
                rename: { _ in },
                stash: { _ in },
                copyHandoffPrompt: { _ in },
                delete: { _ in }
            )
        )
        XCTAssertEqual(unpinnedMenu.items.map(\.title), [
            "Pin",
            "Rename",
            "Stash",
            "Handoff",
            "",
            "Delete"
        ])

        for index in [0, 1, 2, 3, 5] {
            let item = menu.items[index]
            XCTAssertTrue(item.target === item)
            XCTAssertTrue(try NSApplication.shared.sendAction(
                XCTUnwrap(item.action),
                to: item.target,
                from: item
            ))
        }

        XCTAssertEqual(invocations.map(\.0), ["pin", "rename", "stash", "copy", "delete"])
        XCTAssertEqual(invocations.map(\.1), Array(repeating: target, count: 5))
    }

    func testHandoffPromptRendersExactBuildAwareMCPAndCLIRouting() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let bindRequest = try WindowRoutingService.parseBindContextRequest([
            "op": .string("bind"),
            "window_id": .int(target.windowID),
            "context_id": .string(target.tabID.uuidString)
        ])
        XCTAssertEqual(bindRequest.op, .bind)
        XCTAssertEqual(bindRequest.windowID, target.windowID)
        XCTAssertEqual(bindRequest.contextID, target.tabID)
        XCTAssertEqual(bindRequest.matchKind, .contextID)

        let expectedDebug = """
        Use RepoPrompt CE to continue this exact Agent Mode session.

        Session title: "Captured"
        Window ID: 7
        Workspace ID: 11111111-1111-1111-1111-111111111111
        Context ID (compose tab): 22222222-2222-2222-2222-222222222222
        Agent session ID: 33333333-3333-3333-3333-333333333333

        MCP:
        1. Call `bind_context` with `{"op":"bind","window_id":7,"context_id":"22222222-2222-2222-2222-222222222222"}`.
        2. Call `agent_manage` with `{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}`.
        3. Consume the returned `<forked_session>` XML before continuing.

        CLI equivalent (`rpce-cli-debug`):
        `rpce-cli-debug -w 7 --context-id 22222222-2222-2222-2222-222222222222 -c agent_manage -j '{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}'`
        """
        let expectedRelease = """
        Use RepoPrompt CE to continue this exact Agent Mode session.

        Session title: "Captured"
        Window ID: 7
        Workspace ID: 11111111-1111-1111-1111-111111111111
        Context ID (compose tab): 22222222-2222-2222-2222-222222222222
        Agent session ID: 33333333-3333-3333-3333-333333333333

        MCP:
        1. Call `bind_context` with `{"op":"bind","window_id":7,"context_id":"22222222-2222-2222-2222-222222222222"}`.
        2. Call `agent_manage` with `{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}`.
        3. Consume the returned `<forked_session>` XML before continuing.

        CLI equivalent (`rpce-cli`):
        `rpce-cli -w 7 --context-id 22222222-2222-2222-2222-222222222222 -c agent_manage -j '{"op":"extract_handoff","session_id":"33333333-3333-3333-3333-333333333333"}'`
        """

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug"),
            expectedDebug
        )
        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli"),
            expectedRelease
        )
    }

    func testHandoffPromptEscapesSessionTitleAsOneHumanReadableLine() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Line 1\n\"quoted\" \\ path — 日本語 👨‍👩‍👧‍👦 \u{85}\u{2028}\u{2029}"
        )

        let prompt = AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug")
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)

        XCTAssertEqual(
            lines[2],
            #"Session title: "Line 1\n\"quoted\" \\ path — 日本語 👨‍👩‍👧‍👦 \u{85}\u{2028}\u{2029}""#
        )
        XCTAssertEqual(prompt.components(separatedBy: "Agent session ID:").count, 2)
        XCTAssertTrue(prompt.contains("Agent session ID: 33333333-3333-3333-3333-333333333333"))
    }

    func testHandoffPromptExplicitEmptyMatchesLegacyPromptByteForByte() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )

        for cliCommandName in ["rpce-cli-debug", "rpce-cli"] {
            XCTAssertEqual(
                AgentSessionHandoffPrompt.render(target: target, cliCommandName: cliCommandName, instructions: ""),
                AgentSessionHandoffPrompt.render(target: target, cliCommandName: cliCommandName)
            )
        }
    }

    func testHandoffPromptAppendsInstructionsVerbatim() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let instructions = "  Lead with this\n\nKeep the blank line\t"
        let legacyPrompt = AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli-debug")

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(
                target: target,
                cliCommandName: "rpce-cli-debug",
                instructions: instructions
            ),
            legacyPrompt + "\n\nAdditional instructions:\n" + instructions
        )
    }

    func testHandoffPromptTreatsWhitespaceOnlyInstructionsAsNonEmpty() throws {
        let target = try AgentChatOptionsMenuTarget(
            windowID: 7,
            workspaceID: XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111")),
            tabID: XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            agentSessionID: XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            tabName: "Captured"
        )
        let instructions = " \n\t"
        let legacyPrompt = AgentSessionHandoffPrompt.render(target: target, cliCommandName: "rpce-cli")

        XCTAssertEqual(
            AgentSessionHandoffPrompt.render(
                target: target,
                cliCommandName: "rpce-cli",
                instructions: instructions
            ),
            legacyPrompt + "\n\nAdditional instructions:\n" + instructions
        )
    }

    func testHandoffInstructionsPolicyAcceptsTwentyThousandAndRejectsTwentyThousandOne() {
        let maximum = AgentSessionHandoffInstructionsPolicy.maximumCharacterCount
        let composedGrapheme = "👨‍👩‍👧‍👦"

        XCTAssertEqual(AgentSessionHandoffInstructionsPolicy.characterCount(of: composedGrapheme), 1)
        XCTAssertEqual(AgentSessionHandoffInstructionsPolicy.validation(of: ""), .valid(count: 0))
        XCTAssertEqual(
            AgentSessionHandoffInstructionsPolicy.validation(of: String(repeating: "a", count: maximum)),
            .valid(count: maximum)
        )
        XCTAssertEqual(
            AgentSessionHandoffInstructionsPolicy.validation(of: String(repeating: "a", count: maximum + 1)),
            .tooLong(count: maximum + 1, maximum: maximum)
        )
    }

    func testSnapshotAndTargetValidationFailClosedAcrossLifecycleChanges() async throws {
        try await withFixture { fixture in
            let snapshot = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot())
            let target = snapshot.target
            XCTAssertEqual(target.windowID, fixture.window.windowID)
            XCTAssertEqual(target.workspaceID, fixture.workspaceID)
            XCTAssertEqual(target.tabID, fixture.tabAID)
            XCTAssertEqual(target.agentSessionID, fixture.sessionAID)
            XCTAssertEqual(target.tabName, "Alpha")
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID + 1,
                    workspaceID: target.workspaceID,
                    tabID: target.tabID,
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: UUID(),
                    tabID: target.tabID,
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: target.workspaceID,
                    tabID: UUID(),
                    agentSessionID: target.agentSessionID,
                    tabName: target.tabName
                )
            ))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(
                AgentChatOptionsMenuTarget(
                    windowID: target.windowID,
                    workspaceID: target.workspaceID,
                    tabID: target.tabID,
                    agentSessionID: UUID(),
                    tabName: target.tabName
                )
            ))

            await fixture.window.promptManager.switchComposeTab(fixture.tabBID)
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabBID)
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, true)
            XCTAssertEqual(fixture.tab(fixture.tabBID)?.isPinned, false)

            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabAID)
            XCTAssertNil(fixture.window.agentChatTitleClusterMenuSnapshot())
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabBID)

            fixture.window.promptManager.renameComposeTab(fixture.tabAID, to: "Alpha Renamed")
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, true)
            fixture.window.promptManager.renameComposeTab(fixture.tabAID, to: "Alpha")
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            fixture.sessionA.testInstallPersistentSessionBinding(sessionID: UUID())
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            fixture.window.agentChatTitleClusterMenuActions().togglePin(target)
            XCTAssertEqual(fixture.tab(fixture.tabAID)?.isPinned, true)
            XCTAssertEqual(fixture.tab(fixture.tabBID)?.isPinned, false)
        }
    }

    func testQuickHandoffUsesCurrentStoredDefault() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            var storedDefault = "Earlier default"
            var providerReadCount = 0
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: {
                    providerReadCount += 1
                    return storedDefault
                },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            storedDefault = "Current default"
            actions.copyHandoffPrompt(target)

            XCTAssertEqual(providerReadCount, 1)
            XCTAssertEqual(writeCount, 1)
            XCTAssertEqual(
                clipboard,
                AgentSessionHandoffPrompt.render(
                    target: target,
                    cliCommandName: MCPFilesystemConstants.identity.pathCLICommandName,
                    instructions: "Current default"
                )
            )
        }
    }

    func testQuickHandoffRejectsStaleTargetWithoutClipboardWrite() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            var providerReadCount = 0
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: {
                    providerReadCount += 1
                    return "Saved default"
                },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            fixture.window.promptManager.renameComposeTab(target.tabID, to: "Stale")
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
            actions.copyHandoffPrompt(target)

            XCTAssertEqual(providerReadCount, 0)
            XCTAssertEqual(writeCount, 0)
            XCTAssertEqual(clipboard, "sentinel")
        }
    }

    func testQuickHandoffReportsOversizedStoredInstructionsWithoutCopying() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            let maximum = AgentSessionHandoffInstructionsPolicy.maximumCharacterCount
            let oversized = String(repeating: "a", count: maximum + 1)
            var feedback: [(count: Int, maximum: Int)] = []
            var clipboard = "sentinel"
            var writeCount = 0
            let actions = fixture.window.agentChatTitleClusterMenuActions(
                handoffInstructionsProvider: { oversized },
                handoffOversizedFeedback: { feedback.append((count: $0, maximum: $1)) },
                copyToClipboard: { value in
                    clipboard = value
                    writeCount += 1
                }
            )

            actions.copyHandoffPrompt(target)

            XCTAssertEqual(feedback.count, 1)
            XCTAssertEqual(feedback.first?.count, maximum + 1)
            XCTAssertEqual(feedback.first?.maximum, maximum)
            XCTAssertEqual(writeCount, 0)
            XCTAssertEqual(clipboard, "sentinel")
        }
    }

    func testGuardedCloseAndStashRejectStaleMutationContext() async throws {
        try await withFixture { fixture in
            await fixture.window.promptManager.closeComposeTab(
                fixture.tabAID,
                isMutationContextCurrent: { false }
            )
            XCTAssertNotNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))

            await fixture.window.promptManager.stashTab(
                fixture.tabAID,
                isMutationContextCurrent: { false }
            )
            XCTAssertNotNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))
            XCTAssertFalse(
                fixture.window.workspaceManager.activeWorkspace?.stashedTabs
                    .contains(where: { $0.tab.id == fixture.tabAID }) == true
            )
        }
    }

    /// A Codex start whose tab loses its MCP routing fails with an error, so an archive takes the
    /// start's message back first.
    func testArchivingTakesACodexStartsMessageBackBeforeItsRoutingGoes() async throws {
        try await withFixture { fixture in
            let window = fixture.window
            let tab = try XCTUnwrap(fixture.tab(fixture.tabAID))
            let connectionID = UUID()
            window.mcpServer.tabContextByConnectionID[connectionID] = MCPServerViewModel.TabContextSnapshot(
                tabID: tab.id,
                windowID: window.windowID,
                workspaceID: fixture.workspaceID,
                promptText: tab.promptText,
                selection: tab.selection,
                selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
                tabName: tab.name,
                runID: UUID(),
                activeAgentSessionID: fixture.sessionAID,
                explicitlyBound: false
            )
            let session = fixture.sessionA
            session.selectedAgent = .codexExec
            XCTAssertNotNil(session.installStartupTicketIfAbsent())
            var hadRouting: [Bool] = []
            session.codexDispatchSerialGate.onStop(session.codexDispatchSerialGate.issueTicket()) { _ in
                hadRouting.append(window.mcpServer.tabContextByConnectionID[connectionID] != nil)
            }

            await window.promptManager.stashTab(tab.id)

            XCTAssertEqual(hadRouting, [true])
            XCTAssertNil(window.mcpServer.tabContextByConnectionID[connectionID], "The routing goes afterwards.")
        }
    }

    func testCloseShortcutArchivesOnlyTheTabThatStillShowsTheChat() async throws {
        try await withFixture { fixture in
            let previous = try fixture.addPreviousTab()
            let prompt = fixture.window.promptManager
            let finished = expectation(description: "Cmd-W archived the tab")
            let token = prompt.addComposeTabsDidRemoveListener { _, _, _, reason, _ in
                if reason == .stash {
                    finished.fulfill()
                }
                return []
            }
            defer { prompt.removeComposeTabsDidRemoveListener(token) }

            fixture.window.closeActiveComposeTabFromShortcut()
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertNotNil(fixture.tab(previous), "Cmd-W must keep the previous tab open")
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.id), [fixture.tabAID])
        }
    }

    func testTitlebarDeleteReportsARefusedSave() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            let token = fixture.window.promptManager.setComposeTabsRemovalPreflight { _, _, _ in
                .abort(.init(stage: .requiredSessionFlush, tabID: target.tabID, message: "Save failed"))
            }
            await fixture.window.deleteAgentChatFromTitlebar(target: target)
            fixture.window.promptManager.removeComposeTabsRemovalPreflight(token)

            XCTAssertNotNil(fixture.tab(target.tabID))
            XCTAssertEqual(fixture.viewModel.ui.sessionSidebar.selectionState.notice?.message, "Save failed", "Show the title bar refusal")

            fixture.viewModel.test_setAgentSessionDeleter { _, _ in }
            await fixture.window.deleteAgentChatFromTitlebar(target: target)

            XCTAssertNil(fixture.tab(target.tabID))
            XCTAssertNil(fixture.viewModel.ui.sessionSidebar.selectionState.notice, "A Delete that worked must clear the earlier refusal")
        }
    }

    func testCloseTabKeepsTheReplacementChat() async throws {
        try await withFixture { fixture in
            let tab = try XCTUnwrap(fixture.tab(fixture.tabAID))
            let next = UUID()
            XCTAssertTrue(fixture.window.workspaceManager.compareAndSetActiveAgentSessionID(
                expected: tab.activeAgentSessionID, replacement: next, forTabID: tab.id, inWorkspaceID: fixture.workspaceID
            ))
            fixture.viewModel.test_setAgentSessionDeleter { _, _ in }
            fixture.sessionA.testInstallPersistentSessionBinding(sessionID: next)
            do {
                try await WindowRoutingService.closeWorkspaceTab(
                    in: fixture.window, workspaceID: fixture.workspaceID, tab: tab, sessionID: fixture.sessionAID
                )
                XCTFail("The close request should fail")
            } catch is MCPError {}
            XCTAssertNotNil(fixture.tab(tab.id), "Close must keep the original tab after its chat changes")
        }
    }

    func testTitlebarDeleteLeavesThePreviousTabOpen() async throws {
        try await withFixture { fixture in
            let previous = try fixture.addPreviousTab()
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            var deleted: [UUID] = []
            fixture.viewModel.test_setAgentSessionDeleter { id, _ in deleted.append(id) }

            await fixture.window.deleteAgentChatFromTitlebar(target: target)
            XCTAssertNotNil(fixture.tab(previous), "Title bar Delete must keep the previous tab open")
            XCTAssertNil(fixture.tab(target.tabID))
            XCTAssertEqual(deleted, [fixture.sessionAID])
        }
    }

    func testGuardedCloseCommitsTabRemovalAfterListenerCleanupInvalidatesTarget() async throws {
        try await withFixture { fixture in
            let target = try XCTUnwrap(fixture.window.agentChatTitleClusterMenuSnapshot()?.target)
            XCTAssertTrue(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))

            await fixture.window.promptManager.closeComposeTab(
                fixture.tabAID,
                isMutationContextCurrent: {
                    fixture.window.agentChatTitleClusterMenuTargetIsValid(target)
                }
            )

            XCTAssertNil(fixture.tab(fixture.tabAID))
            XCTAssertNotNil(fixture.tab(fixture.tabBID))
            XCTAssertNil(fixture.viewModel.explicitActiveSessionID(for: fixture.tabAID))
            XCTAssertFalse(fixture.window.agentChatTitleClusterMenuTargetIsValid(target))
        }
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try await makeFixture()
        do {
            try await body(fixture)
        } catch {
            await cleanup(fixture)
            throw error
        }
        await cleanup(fixture)
    }

    private func makeFixture() async throws -> Fixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentChatTitlebarSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        await window.workspaceManager.awaitInitialized()

        do {
            let workspace = window.workspaceManager.createWorkspace(
                name: "Titlebar Safety",
                repoPaths: [rootURL.path],
                ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "agentChatTitlebarSafetyTests"
            )

            let tabAID = UUID()
            let tabBID = UUID()
            let sessionAID = UUID()
            let sessionBID = UUID()
            let tabA = ComposeTabState(id: tabAID, name: "Alpha", activeAgentSessionID: sessionAID)
            let tabB = ComposeTabState(id: tabBID, name: "Beta", activeAgentSessionID: sessionBID)
            let workspaceIndex = try XCTUnwrap(
                window.workspaceManager.workspaces.firstIndex(where: { $0.id == workspace.id })
            )
            window.workspaceManager.workspaces[workspaceIndex].composeTabs = [tabA, tabB]
            window.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabAID
            window.promptManager.loadComposeTabsFromWorkspace(
                window.workspaceManager.workspaces[workspaceIndex]
            )

            let viewModel = window.agentModeViewModel
            let sessionA = viewModel.session(for: tabAID)
            _ = viewModel.session(for: tabBID)
            viewModel.setAgentModeActive(true)
            viewModel.test_setCurrentTabIDOverride(tabAID)
            window.setAgentTitlebarAccessoryVisible(true, onNewSession: {})

            return Fixture(
                window: window,
                rootURL: rootURL,
                workspaceID: workspace.id,
                viewModel: viewModel,
                tabAID: tabAID,
                tabBID: tabBID,
                sessionAID: sessionAID,
                sessionA: sessionA
            )
        } catch {
            window.beginClose()
            await window.tearDown()
            await window.workspaceFilesViewModel.stopFileWatchers()
            WindowStatesManager.shared.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: rootURL)
            throw error
        }
    }

    private func cleanup(_ fixture: Fixture) async {
        fixture.viewModel.test_setCurrentTabIDOverride(nil)
        fixture.window.setAgentTitlebarAccessoryVisible(false)
        fixture.window.beginClose()
        await fixture.window.tearDown()
        await fixture.window.workspaceFilesViewModel.stopFileWatchers()
        WindowStatesManager.shared.unregisterWindowState(fixture.window)
        try? FileManager.default.removeItem(at: fixture.rootURL)
    }

    private final class ButtonActionProbe: NSObject {
        var senders: [NSButton] = []

        @objc func activate(_ sender: NSButton) {
            senders.append(sender)
        }
    }

    private struct Fixture {
        let window: WindowState
        let rootURL: URL
        let workspaceID: UUID
        let viewModel: AgentModeViewModel
        let tabAID: UUID
        let tabBID: UUID
        let sessionAID: UUID
        let sessionA: AgentModeViewModel.TabSession

        @MainActor
        func addPreviousTab() throws -> UUID {
            let previous = ComposeTabState(name: "Previous")
            let manager = window.workspaceManager
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspaceID })
            manager.workspaces[index].composeTabs.append(previous)
            let workspace = manager.workspaces[index]
            window.promptManager.loadComposeTabsFromWorkspace(workspace)
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspaceID, activationEpoch: 1)
            let entry = AgentSessionIndexEntry(
                id: sessionAID, tabID: previous.id, name: "Previous", lastUserMessageAt: Date(), savedAt: Date(),
                lastRunStateRaw: nil, itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
                autoEditEnabled: false, parentSessionID: nil, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            viewModel.test_installSessionIndexSnapshot([sessionAID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
            return previous.id
        }

        @MainActor
        func tab(_ id: UUID) -> ComposeTabState? {
            window.workspaceManager.activeWorkspace?.composeTabs.first(where: { $0.id == id })
        }
    }
}
