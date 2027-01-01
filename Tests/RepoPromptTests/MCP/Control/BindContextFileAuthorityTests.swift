import Darwin
import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    final class BindContextFileAuthorityTests: XCTestCase {
        @MainActor
        func testBindStoresAuthorityConsumedByNextFileOperation() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            try fixture.window.mcpServer.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                from: metadata(for: fixture)
            )

            XCTAssertTrue(authority.hasSameRoutingAuthority(as: consumed))
            XCTAssertEqual(consumed.lookupContext, authority.lookupContext)
        }

        @MainActor
        func testRepeatedBindRefreshesStoredAuthorityWithoutChangingRoute() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let first = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try fixture.window.mcpServer.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: first
            )
            fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()
            let refreshed = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            fixture.window.mcpServer.updateBoundFileToolAuthority(
                connectionID: fixture.connectionID,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                authority: refreshed
            )
            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                from: metadata(for: fixture)
            )

            XCTAssertTrue(refreshed.hasSameRoutingAuthority(as: consumed))
            XCTAssertFalse(first.hasSameRoutingAuthority(as: consumed))
        }

        @MainActor
        func testFailedReplacementPreservesPriorBinding() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try fixture.window.mcpServer.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            let prior = fixture.window.mcpServer.connectionBindingSnapshot(
                forConnection: fixture.connectionID
            )

            XCTAssertThrowsError(try fixture.window.mcpServer.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: UUID(),
                workspaceID: UUID(),
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            ))

            let retained = fixture.window.mcpServer.connectionBindingSnapshot(
                forConnection: fixture.connectionID
            )
            XCTAssertEqual(retained.windowID, prior.windowID)
            XCTAssertEqual(retained.workspaceID, prior.workspaceID)
            XCTAssertEqual(retained.tabID, prior.tabID)
            XCTAssertEqual(retained.explicitlyBound, prior.explicitlyBound)
        }

        @MainActor
        func testSupersededCatalogRejectsPreviouslyIssuedAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            fixture.window.workspaceManager.republishReadyRootCatalogWithNextGenerationForTesting()

            do {
                try await authority.validate(
                    workspaceManager: fixture.window.workspaceManager,
                    store: fixture.window.promptManager.workspaceFileContextStore
                )
                XCTFail("A superseded readiness ticket must not remain usable")
            } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                XCTAssertEqual(failure, .superseded)
            }

            var enteredCommit = false
            let performed = try await fixture.window.mcpServer.performIfFileToolAuthorityIsCurrent(
                authority,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            ) {
                enteredCommit = true
            }
            XCTAssertFalse(performed)
            XCTAssertFalse(enteredCommit)
        }

        @MainActor
        func testCanonicalRootMutationAfterCaptureRejectsAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            let additionalRoot = try makeTemporaryRoot()
            let loaded = try await fixture.window.promptManager.workspaceFileContextStore.loadRoot(
                path: additionalRoot.path,
                kind: .primaryWorkspace
            )
            addTeardownBlock {
                await fixture.window.promptManager.workspaceFileContextStore.unloadRoot(id: loaded.id)
            }

            do {
                try await authority.validate(
                    workspaceManager: fixture.window.workspaceManager,
                    store: fixture.window.promptManager.workspaceFileContextStore
                )
                XCTFail("A changed canonical root set must invalidate captured authority")
            } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                XCTAssertEqual(failure, .mismatchedProjection)
            }
        }

        @MainActor
        func testAffinityFailurePreservesPriorBindingAndAuthority() async throws {
            let prior = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let replacement = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let priorAuthority = try await prior.window.mcpServer.resolveFileToolAuthority(
                tabID: prior.contextID,
                workspaceID: prior.workspace.id
            )
            try prior.window.mcpServer.bindTabForConnection(
                connectionID: prior.connectionID,
                clientName: nil,
                tabID: prior.contextID,
                workspaceID: prior.workspace.id,
                windowID: prior.window.windowID,
                frozenFileToolAuthority: priorAuthority
            )
            let replacementAuthority = try await replacement.window.mcpServer.resolveFileToolAuthority(
                tabID: replacement.contextID,
                workspaceID: replacement.workspace.id
            )
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [prior.window, replacement.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            let service = WindowRoutingService(
                windowStates: WindowStatesManager.shared,
                networkMgr: ServerNetworkManager.shared,
                setActiveWindowForCurrentConnection: { _ in throw AffinityFailure.injected }
            )

            do {
                _ = try await service.test_bindTarget(
                    windowID: replacement.window.windowID,
                    workspaceID: replacement.workspace.id,
                    tabID: replacement.contextID,
                    repoPaths: replacement.workspace.repoPaths,
                    connectionID: prior.connectionID,
                    authority: replacementAuthority
                )
                XCTFail("The injected affinity failure must reject replacement")
            } catch {
                XCTAssertTrue(error is AffinityFailure)
            }

            let retained = prior.window.mcpServer.connectionBindingSnapshot(forConnection: prior.connectionID)
            XCTAssertEqual(retained.windowID, prior.window.windowID)
            XCTAssertEqual(retained.workspaceID, prior.workspace.id)
            XCTAssertEqual(retained.tabID, prior.contextID)
            let consumed = try await prior.window.mcpServer.requiredFileToolLookupContext(from: metadata(for: prior))
            XCTAssertTrue(priorAuthority.hasSameRoutingAuthority(as: consumed))
            XCTAssertNil(replacement.window.mcpServer.boundTabID(forConnection: prior.connectionID))
        }

        @MainActor
        func testOneShotHintOnUnboundConnectionResolvesAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let expected = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                from: hintMetadata(for: fixture)
            )

            XCTAssertEqual(consumed.lookupContext, expected.lookupContext)
            XCTAssertNil(fixture.window.mcpServer.boundTabID(forConnection: fixture.connectionID))
        }

        @MainActor
        func testOneShotHintOnUnboundConnectionHydratesAgentSessionAuthority() async throws {
            let fixture = try await makeFixture(
                rootPaths: [makeTemporaryRoot().path],
                activeAgentSessionID: UUID()
            )
            installWorktreeBindingHydration(on: fixture.window.mcpServer)

            let consumed = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                from: hintMetadata(for: fixture)
            )

            XCTAssertNil(consumed.lookupContext.bindingProjection)
            XCTAssertNil(fixture.window.mcpServer.boundTabID(forConnection: fixture.connectionID))
        }

        @MainActor
        func testBoundRouteReplacedDuringHydrationIsSuperseded() async throws {
            let replacementTabID = UUID()
            let fixture = try await makeFixture(
                rootPaths: [makeTemporaryRoot().path],
                activeAgentSessionID: UUID(),
                additionalTabIDs: [replacementTabID]
            )
            let server = fixture.window.mcpServer
            for tabID in [replacementTabID, fixture.contextID] {
                var replacementGeneration: UInt64?
                installWorktreeBindingHydration(on: server) {
                    replacementGeneration = self.replaceBinding(with: tabID, in: fixture)
                }
                try bind(fixture.contextID, in: fixture)
                let staleCompletionsBefore = server.fileToolLookupContextStaleCompletionCount
                let label = tabID == fixture.contextID ? "bound to the same tab again" : "bound to another tab"

                await assertSuperseded(label) {
                    _ = try await server.requiredFileToolLookupContext(from: metadata(for: fixture))
                }
                try assertBinding(in: fixture, isStill: tabID, generation: replacementGeneration, label)
                // Pins the failure to the post-hydration binding check, the only stale completion on this path.
                XCTAssertEqual(server.fileToolLookupContextStaleCompletionCount, staleCompletionsBefore + 1, label)
            }
        }

        /// A window without a routing coordinator still serves a read whose tab's Agent session only that read loads.
        /// A change to the bound tab during the load is kept.
        @MainActor
        func testFallbackReadUsesTheBindingHydratedByThatRead() async throws {
            let root = try makeTemporaryRoot()
            let fixture = try await makeFixture(rootPaths: [root.path], activeAgentSessionID: UUID())
            let server = fixture.window.mcpServer
            XCTAssertNil(server.domainRoutingCoordinator)
            installWorktreeBindingHydration(on: server) {
                server.tabContextByConnectionID[fixture.connectionID]?.promptText = "Edited during the load"
            }
            try bind(fixture.contextID, in: fixture)
            let selected = try XCTUnwrap(server.tabContextByConnectionID[fixture.connectionID])
            XCTAssertEqual(selected.worktreeBindingState, .unhydrated)
            XCTAssertNil(selected.frozenFileToolAuthority)
            server.setRequestMetadataOverrideForTesting(metadata(for: fixture))
            defer { server.setRequestMetadataOverrideForTesting(nil) }

            let read = try await server.resolveDomainReadContext(
                toolName: MCPWindowToolName.readFile, requirement: .workspaceRequired
            )
            defer { server.releaseDomainReadAppExecutionContext(for: read) }

            let lookup = try XCTUnwrap(server.domainReadAppExecutionContext(for: read)).lookupContext
            let roots = await fixture.window.promptManager.workspaceFileContextStore.rootRefs(scope: lookup.rootScope)
            XCTAssertEqual(roots.map(\.standardizedFullPath), [StandardizedPath.absolute(root.path)])
            let bound = try XCTUnwrap(server.tabContextByConnectionID[fixture.connectionID])
            XCTAssertEqual(bound.worktreeBindingState, .hydrated([]))
            XCTAssertEqual(bound.promptText, "Edited during the load")
        }

        @MainActor
        func testBoundRouteWithoutFrozenAuthorityResolvesAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let server = fixture.window.mcpServer
            try server.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID
            )
            installRootCatalogCaptureHook(on: fixture) {}

            let consumed = try await server.requiredFileToolLookupContext(from: metadata(for: fixture))

            XCTAssertEqual(server.boundTabID(forConnection: fixture.connectionID), fixture.contextID)
            XCTAssertNil(consumed.lookupContext.bindingProjection)
        }

        @MainActor
        func testOneShotHintWhoseTabChangesDuringHydrationIsSuperseded() async throws {
            let fixture = try await makeFixture(
                rootPaths: [makeTemporaryRoot().path],
                activeAgentSessionID: UUID()
            )
            installWorktreeBindingHydration(on: fixture.window.mcpServer) {
                Self.reassignAgentSession(of: fixture)
            }

            await assertSuperseded {
                _ = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                    from: hintMetadata(for: fixture)
                )
            }
        }

        @MainActor
        func testOneShotHintWhoseTabChangesDuringRootCatalogWaitIsSuperseded() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            installRootCatalogCaptureHook(on: fixture) {
                Self.reassignAgentSession(of: fixture)
            }

            await assertSuperseded {
                _ = try await fixture.window.mcpServer.requiredFileToolLookupContext(
                    from: hintMetadata(for: fixture)
                )
            }
        }

        /// A call that names a tab binds nothing, also when it changes the tab's prompt. A later binding follows only
        /// its own tab.
        @MainActor
        func testATabNamedForOneCallDoesNotChangeALaterBinding() async throws {
            let otherTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [otherTab])
            let server = fixture.window.mcpServer
            func connection(
                naming named: UUID, _ use: () async throws -> MCPServerViewModel.TabContextSnapshot
            ) async throws -> UUID {
                let connectionID = UUID()
                let hint = MCPServerViewModel.TabContextHint(
                    tabID: named, workspaceID: fixture.workspace.id, windowID: fixture.window.windowID
                )
                let used = try await ServerNetworkManager.$currentConnectionID.withValue(connectionID) {
                    try await ServerNetworkManager.$currentTabContextHint.withValue(hint, operation: use)
                }
                XCTAssertEqual(used.tabID, named)
                XCTAssertNil(server.connectionBindingSnapshot(forConnection: connectionID).tabID)
                return connectionID
            }
            func connection(naming named: UUID, thenBoundTo tabID: UUID) async throws -> UUID {
                let connectionID = try await connection(naming: named) {
                    try await server.requireCurrentTabContext(toolName: MCPWindowToolName.oracleSend)
                }
                try server.bindTabForConnection(
                    connectionID: connectionID, clientName: nil, tabID: tabID,
                    workspaceID: fixture.workspace.id, windowID: fixture.window.windowID
                )
                return connectionID
            }
            let boundToOther = try await connection(naming: fixture.contextID, thenBoundTo: otherTab)
            let boundToShown = try await connection(naming: otherTab, thenBoundTo: fixture.contextID)

            fixture.window.promptManager.promptText = "Edited"
            fixture.window.workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true, touchModified: false)
            let followed = await MCPWindowTestSupport.waitUntil {
                server.tabContextByConnectionID[boundToShown]?.promptText == "Edited"
            }
            XCTAssertTrue(followed)
            XCTAssertEqual(server.tabContextByConnectionID[boundToOther]?.promptText, "")

            let editor = try await connection(naming: otherTab) {
                try await server.updateCurrentTabContext(toolName: MCPWindowToolName.prompt) { $0.promptText = "Named" }
            }
            server.removeTabContext(forConnectionID: editor, clientName: nil, windowID: nil)
            XCTAssertNil(server.connectionBindingSnapshot(forConnection: editor).windowID)
        }

        /// A change of the earlier tab can still be on its way when the connection is bound to another tab. The new
        /// binding doesn't take it.
        @MainActor
        func testAChangeOnItsWayFromAnEarlierTabDoesNotReachANewBinding() async throws {
            let otherTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [otherTab])
            let server = fixture.window.mcpServer
            let manager = fixture.window.workspaceManager
            try bind(fixture.contextID, in: fixture)
            var delivered = false
            let delivery = manager.composeTabSnapshotPublisher(for: fixture.contextID)
                .receive(on: RunLoop.main)
                .sink { _ in delivered = true }
            defer { delivery.cancel() }
            fixture.window.promptManager.promptText = "Edited"
            manager.publishActiveComposeTabSnapshot(commitToMemory: true, touchModified: false)
            // Delivers the change to the connection's mirror. The task that the mirror starts can't run before this test waits.
            func deliver() {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
            }
            for _ in 0 ..< 20 where !delivered {
                deliver()
            }
            XCTAssertTrue(delivered)
            XCTAssertEqual(server.tabContextByConnectionID[fixture.connectionID]?.promptText, "")

            try bind(otherTab, in: fixture)
            await Task { @MainActor in }.value

            XCTAssertEqual(server.tabContextByConnectionID[fixture.connectionID]?.tabID, otherTab)
            XCTAssertEqual(server.tabContextByConnectionID[fixture.connectionID]?.promptText, "")
        }

        /// A call for one tab reads no other checkout when that tab can't be used. A call that names only a window, over
        /// a connection without a binding, reads the window's.
        @MainActor
        func testATabThatCannotBeUsedIsNotReplacedByTheWindowsCheckout() async throws {
            let otherTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [otherTab])
            let server = fixture.window.mcpServer
            let failClosed = AgentWorkspaceLookupContextResolver.failClosedLookupContext.rootScope
            func naming(_ tabID: UUID, isFromWindowRoute: Bool = false) -> MCPServerViewModel.RequestMetadata {
                MCPServerViewModel.RequestMetadata(
                    connectionID: fixture.connectionID, clientName: nil, windowID: fixture.window.windowID,
                    tabContextHint: .init(
                        tabID: tabID, workspaceID: fixture.workspace.id, windowID: fixture.window.windowID,
                        isFromWindowRoute: isFromWindowRoute
                    )
                )
            }
            let gone = UUID()
            let cases: [(label: String, bound: UUID?, metadata: MCPServerViewModel.RequestMetadata, scope: WorkspaceLookupRootScope)] = [
                ("names a closed tab", nil, naming(gone), failClosed),
                ("names another tab than its connection's", otherTab, naming(fixture.contextID), failClosed),
                ("lost its connection's tab", nil, windowMetadata(for: fixture, boundTo: otherTab), failClosed),
                ("names only a window", nil, naming(gone, isFromWindowRoute: true), .visibleWorkspace)
            ]
            for (label, bound, metadata, scope) in cases {
                if let bound {
                    try bind(bound, in: fixture)
                }
                let lookup = await server.resolveFileToolLookupContext(from: metadata)
                XCTAssertEqual(lookup.rootScope, scope, label)
                if scope == failClosed {
                    for tool in [MCPWindowToolName.manageWorktree, MCPWindowToolName.git] {
                        do {
                            let op = tool == MCPWindowToolName.git ? "status" : "list"
                            try await call(tool, ["op": .string(op)], as: metadata, in: fixture)
                            XCTFail("\(tool) \(label): the call wasn't refused")
                        } catch {
                            XCTAssertFalse("\(error)".contains("repository found"), "\(tool) \(label): \(error)")
                        }
                    }
                }
                server.removeTabContext(
                    forConnectionID: fixture.connectionID, clientName: nil, windowID: fixture.window.windowID
                )
            }
        }

        /// An export goes to the checkout of the tab whose content it holds, also when its connection moves to another
        /// tab before the file is written.
        @MainActor
        func testAnExportGoesToTheCheckoutOfItsOwnTab() async throws {
            let root = try makeTemporaryRoot()
            let binding = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
            let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [binding])
            let shownTab = try XCTUnwrap(fixture.workspace.activeComposeTabID)
            XCTAssertNotEqual(shownTab, fixture.contextID)

            try await changing(at: .promptExportDestinationAuthorization) {
                try? self.bind(shownTab, in: fixture)
            } during: {
                try await call(
                    MCPWindowToolName.prompt,
                    ["op": .string("export"), "path": .string(root.appendingPathComponent("export.md").path)],
                    in: fixture
                )
            }

            XCTAssertEqual(fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.tabID, shownTab)
            XCTAssertTrue(FileManager.default.fileExists(atPath: binding.worktreeRootPath + "/export.md"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("export.md").path))
        }

        /// An `oracle_send` that names a window and a chat continues that chat in the chat's own tab, and moves its
        /// connection there.
        @MainActor
        func testAnOracleFollowUpThatNamesAWindowUsesItsChatsTab() async throws {
            let chatTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [chatTab])
            let server = fixture.window.mcpServer
            let chat = ChatSession(workspaceID: fixture.workspace.id, composeTabID: chatTab)
            fixture.window.oracleViewModel.sessions = [chat]
            try bind(fixture.contextID, in: fixture)
            var usedTab: UUID?
            server.setOracleChatSendOverrideForTesting { _, _, context, _ in
                usedTab = context?.tabID
                return ["chat_id": .string(chat.id.uuidString), "response": .string("ok")]
            }
            server.setRequestMetadataOverrideForTesting(windowMetadata(for: fixture, boundTo: fixture.contextID))
            defer {
                server.setOracleChatSendOverrideForTesting(nil)
                server.setRequestMetadataOverrideForTesting(nil)
            }

            _ = try await server.executeOracleSendForTesting(args: [
                "message": .string("Go on."), "chat_id": .string(chat.id.uuidString)
            ])

            XCTAssertEqual(usedTab, chatTab)
            XCTAssertEqual(server.tabContextByConnectionID[fixture.connectionID]?.tabID, chatTab)
        }

        /// Tools that read their connection's binding themselves need the tab it was bound to, too, when the call names
        /// only a window. Without that binding they refuse the call, and the shown tab doesn't stand in for it.
        @MainActor
        func testAgentToolsNeedTheTabThatTheirConnectionWasBoundTo() async throws {
            let boundTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [boundTab])
            let window = fixture.window
            let server = window.mcpServer
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [window]
            defer { WindowStatesManager.shared.allWindows = previousWindows }
            let metadata = windowMetadata(for: fixture, boundTo: boundTab)
            func sourceTab() async throws -> UUID {
                try await server.resolveAgentRunOracleReviewLaunchSnapshot(metadata: metadata, targetWindow: window).tabID
            }
            let calls: [(tool: String, call: () async throws -> Void)] = [
                ("agent_run", { _ = try await sourceTab() }),
                ("ask_user", { _ = try await server.requireCurrentTabContext(toolName: MCPWindowToolName.askUser) }),
                ("set_status", {
                    _ = try await server.resolveAgentSessionLifecycleMutationTargetForTesting(connectionID: fixture.connectionID)
                })
            ]
            func assertRefused(_ label: String) async {
                for (tool, call) in calls {
                    do {
                        try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                            try await ServerNetworkManager.$currentExplicitWindowRoutingHint
                                .withValue(metadata.explicitWindowRoutingHint, operation: call)
                        }
                        XCTFail("\(tool), \(label): the call wasn't refused")
                    } catch {
                        XCTAssertTrue("\(error)".contains("Retryable bound_tab_changed"), "\(tool), \(label): \(error)")
                    }
                }
            }
            let networkManager = ServerNetworkManager.shared
            addTeardownBlock { await networkManager.setRunPurpose(.unknown, for: fixture.connectionID) }

            try bind(boundTab, in: fixture)
            let bound = try await sourceTab()
            XCTAssertEqual(bound, boundTab)
            try bind(fixture.contextID, in: fixture)
            await assertRefused("bound to another tab")
            server.removeTabContext(forConnectionID: fixture.connectionID, clientName: nil, windowID: window.windowID)
            await assertRefused("no binding")
            await networkManager.setRunPurpose(.agentModeRun, for: fixture.connectionID)
            await assertRefused("no binding, in an agent's run")

            // An agent's run can't call bind_context, so it gets the advice for its other routing failures.
            XCTAssertThrowsError(try server.requireBoundTab(
                of: windowMetadata(for: fixture, boundTo: boundTab, byRun: true).explicitWindowRoutingHint
            )) { error in
                XCTAssertTrue("\(error)".contains(boundTab.uuidString), "\(error)")
                XCTAssertTrue("\(error)".contains("Retry the tool call once."), "\(error)")
                XCTAssertFalse("\(error)".contains("bind_context"), "\(error)")
            }
        }

        /// A read's file is selected in the tab it was read for. If the connection is bound to another tab right before the
        /// selection is written, neither tab gets the file.
        @MainActor
        func testAReadsLateSelectionIsNotWrittenAfterItsConnectionMoved() async throws {
            let readTab = UUID()
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path], additionalTabIDs: [readTab])
            let server = fixture.window.mcpServer
            let manager = fixture.window.workspaceManager
            let file = StoredSelection(selectedPaths: [fixture.workspace.repoPaths[0] + "/Read.swift"])
            for moves in [true, false] {
                try bind(readTab, in: fixture)
                let bound = try XCTUnwrap(server.tabContextByConnectionID[fixture.connectionID])
                let key = try XCTUnwrap(server.readFileAutoSelectionContextKey(forReadOf: bound, connectionID: fixture.connectionID))
                let result = await server.acceptReadFileAutoSelection(
                    selection: file, lookupContext: .visibleWorkspace, contextKey: key, expectedBaseSelection: StoredSelection(),
                    automaticCodemapDisposition: .preserve,
                    publicationRevoked: {
                        if moves {
                            try? self.bind(fixture.contextID, in: fixture)
                        }
                        return false
                    }
                )
                XCTAssertEqual(result == nil, moves)
                XCTAssertEqual(manager.composeTab(with: readTab)?.selection.selectedPaths, moves ? [] : file.selectedPaths)
                XCTAssertEqual(manager.composeTab(with: fixture.contextID)?.selection.selectedPaths, [])
            }
        }

        @MainActor
        func testRunCarryingHintOnUnboundConnectionIsSuperseded() async throws {
            let fixture = try await makeFixture(rootPaths: [makeTemporaryRoot().path])
            let server = fixture.window.mcpServer
            server.connectionIDToRunID[fixture.connectionID] = UUID()
            addTeardownBlock { @MainActor in
                server.connectionIDToRunID.removeValue(forKey: fixture.connectionID)
            }

            await assertSuperseded {
                _ = try await server.requiredFileToolLookupContext(from: hintMetadata(for: fixture))
            }
        }

        @MainActor
        func testBoundRouteReplacedDuringRootCatalogWaitIsSuperseded() async throws {
            // The read that keeps its tab has just loaded the tab's Agent session, so only the generation shows the rebind.
            for (label, keepsTab) in [
                ("bound to another tab", false),
                ("bound to the same tab again after its session loaded", true)
            ] {
                let replacementTabID = UUID()
                let fixture = try await makeFixture(
                    rootPaths: [makeTemporaryRoot().path],
                    activeAgentSessionID: keepsTab ? UUID() : nil,
                    additionalTabIDs: [replacementTabID]
                )
                let server = fixture.window.mcpServer
                let tabID = keepsTab ? fixture.contextID : replacementTabID
                if keepsTab {
                    installWorktreeBindingHydration(on: server)
                }
                try bind(fixture.contextID, in: fixture)
                var replacementGeneration: UInt64?
                installRootCatalogCaptureHook(on: fixture) {
                    replacementGeneration = self.replaceBinding(with: tabID, in: fixture)
                }

                await assertSuperseded(label) {
                    _ = try await server.requiredFileToolLookupContext(from: metadata(for: fixture))
                }
                try assertBinding(in: fixture, isStill: tabID, generation: replacementGeneration, label)
            }
        }

        @MainActor
        func testBindSerializesHeldHydrationAsRetryableAuthorityFailure() async throws {
            let root = try makeTemporaryRoot()
            let targetWindow = WindowState()
            await targetWindow.workspaceManager.awaitInitialized()
            let contextID = UUID()
            let workspace = WorkspaceModel(
                name: "Held Hydration",
                repoPaths: [root.path],
                composeTabs: [ComposeTabState(id: contextID, name: "Context")],
                activeComposeTabID: contextID
            )
            targetWindow.workspaceManager.workspaces = [workspace]
            let gate = RootHydrationSuspensionGate()
            targetWindow.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { _ in
                await gate.hold()
            }
            addTeardownBlock { @MainActor in
                targetWindow.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
                await gate.release()
            }
            let switchTask = Task { @MainActor in
                await targetWindow.workspaceManager.switchWorkspace(
                    to: workspace,
                    saveState: false,
                    reason: "bind-context-held-hydration-test"
                )
            }
            await gate.waitUntilHeld()

            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [targetWindow]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await targetWindow.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await targetWindow.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let result = try await connection.client.callTool(name: "bind_context", arguments: [
                "op": .string("bind"),
                "context_id": .string(contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(result.isError, true, toolText(result))
            let data = try XCTUnwrap(toolText(result).data(using: .utf8))
            let response = try JSONDecoder().decode(BindContextResponse.self, from: data)
            XCTAssertEqual(response.changed, false)
            XCTAssertEqual(response.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(response.retryable, true)
            XCTAssertEqual(response.retryAfterMilliseconds, 1000)
            XCTAssertFalse(response.binding.explicit)
            XCTAssertNil(response.binding.contextID)

            await gate.release()
            _ = await switchTask.value
        }

        /// Binding to a tab whose worktree folder is gone, through its Agent session or through the
        /// tab's own worktree scope, refuses with the missing-worktree refusal and keeps the
        /// connection's previous binding.
        @MainActor
        func testBindToDeletedWorktreePreservesPreviousBinding() async throws {
            for owner in MissingWorktreeOwner.allCases {
                try await assertBindToDeletedWorktreePreservesPreviousBinding(ownedBy: owner)
            }
        }

        @MainActor
        private func assertBindToDeletedWorktreePreservesPreviousBinding(ownedBy owner: MissingWorktreeOwner) async throws {
            let root = try makeTemporaryRoot()
            let deletedWorktree = try makeTemporaryRoot()
            try FileManager.default.removeItem(at: deletedWorktree)
            let healthyTabID = UUID()
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: deletedWorktree)
            let fixture = try await makeFixture(
                rootPaths: [root.path],
                activeAgentSessionID: owner == .agentSession ? UUID() : nil,
                worktreeScope: owner == .tab ? .bound([binding]) : nil,
                additionalTabIDs: [healthyTabID]
            )
            if owner == .agentSession {
                installHydratedWorktreeBindings([binding], on: fixture.window.mcpServer)
            }
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await fixture.window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await fixture.window.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let healthy = try await bindContext(healthyTabID, over: connection)
            XCTAssertEqual(healthy.changed, true)
            XCTAssertNil(healthy.errorCode)
            XCTAssertEqual(healthy.binding.contextID, healthyTabID)

            let stale = try await bindContext(fixture.contextID, over: connection)

            let expected = MCPUnavailableWorktreeDiagnostic(
                binding: binding,
                routeContext: .init(tabName: "Context", windowID: fixture.window.windowID)
            )
            XCTAssertEqual(stale.changed, false, "\(owner)")
            XCTAssertEqual(stale.errorCode, "worktree_scope_unavailable", "\(owner)")
            XCTAssertEqual(stale.error, expected.message, "\(owner)")
            XCTAssertEqual(stale.retryable, false, "\(owner)")
            XCTAssertNil(stale.retryAfterMilliseconds, "\(owner)")
            XCTAssertEqual(stale.binding, healthy.binding, "\(owner)")
            XCTAssertEqual(
                fixture.window.mcpServer.connectionBindingSnapshot(forConnection: connection.connectionID).tabID,
                healthyTabID,
                "\(owner)"
            )
        }

        /// A lifetime check can fail while the worktree folder still exists, for example when the
        /// store no longer owns the session root. That isn't a missing folder, so it stays generic.
        @MainActor
        func testExistingDirectoryWithRevokedWorktreeAuthorityKeepsGenericFailure() async throws {
            let root = try makeTemporaryRoot()
            let worktreeRoot = try makeTemporaryRoot()
            let sessionID = UUID()
            let fixture = try await makeFixture(rootPaths: [root.path], activeAgentSessionID: sessionID)
            installHydratedWorktreeBindings(
                [worktreeBinding(logicalRoot: root, worktreeRoot: worktreeRoot)],
                on: fixture.window.mcpServer
            )
            let store = fixture.window.promptManager.workspaceFileContextStore
            let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
            addTeardownBlock { await materializer.release(sessionID: sessionID) }
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            XCTAssertNotNil(authority.lookupContext.bindingProjection)

            await materializer.release(sessionID: sessionID)

            do {
                try await authority.validate(workspaceManager: fixture.window.workspaceManager, store: store)
                XCTFail("Revoked session-root ownership must invalidate captured authority")
            } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                XCTAssertEqual(failure, .worktreeScopeUnavailable)
                XCTAssertTrue(failure.retryable)
                XCTAssertEqual(failure.retryAfterMilliseconds, 1000)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot.path))
        }

        /// When the tab's Agent session moves to another worktree, each reader refuses its connection's stored
        /// checkout once and then reads the session's current worktree, also after another move. The old
        /// worktree can still be loaded for another owner, or already be gone, and the session's worktrees
        /// can still have to be loaded from its saved state.
        @MainActor
        func testStoredCheckoutFollowsItsSessionToAnotherWorktree() async throws {
            for reader in StoredCheckoutReader.allCases {
                for (keepsOldWorktree, isLoaded) in [(true, true), (false, true), (true, false)] {
                    let label = "\(reader), old worktree kept: \(keepsOldWorktree), session loaded: \(isLoaded)"
                    let root = try makeTemporaryRoot()
                    let bindings = try (0 ..< 3).map { _ in
                        try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                    }
                    let sessionID = UUID()
                    let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: sessionID, bindings: [bindings[0]])
                    let materializer = WorkspaceRootBindingProjectionMaterializer(
                        store: fixture.window.promptManager.workspaceFileContextStore
                    )
                    if keepsOldWorktree {
                        let kept = await materializer.materialize(sessionID: UUID(), bindings: [bindings[0]])
                        XCTAssertEqual(kept?.isFullyMaterialized, true, label)
                    }

                    for binding in bindings.dropFirst() {
                        installHydratedWorktreeBindings([binding], on: fixture.window.mcpServer)
                        if !isLoaded {
                            var state = AgentSessionWorktreeBindingState.unhydrated
                            fixture.window.mcpServer.agentWorktreeBindingStateProvider = { _, _ in state }
                            fixture.window.mcpServer.agentWorktreeBindingStateResolver = { _, _ in
                                state = .hydrated([binding])
                                return state
                            }
                        }
                        let moved = await materializer.materialize(sessionID: sessionID, bindings: [binding])
                        XCTAssertEqual(moved?.isFullyMaterialized, true, label)
                        if binding == bindings[1] {
                            let staleRead = try await worktrees(readBy: reader, in: fixture)
                            XCTAssertNil(staleRead, label)
                        }
                        let read = try await worktrees(readBy: reader, in: fixture)
                        XCTAssertEqual(read, [binding.worktreeRootPath], label)
                    }
                }
            }
        }

        /// Binding again while the session is on another worktree must not leave the connection refused for
        /// good once the session moves back.
        @MainActor
        func testStoredCheckoutFollowsItsSessionBackAfterAnotherBind() async throws {
            for reader in StoredCheckoutReader.allCases {
                let root = try makeTemporaryRoot()
                let first = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                let second = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [first])
                let server = fixture.window.mcpServer
                installHydratedWorktreeBindings([second], on: server)
                let authority = try await server.resolveFileToolAuthority(
                    tabID: fixture.contextID,
                    workspaceID: fixture.workspace.id
                )
                server.updateBoundFileToolAuthority(
                    connectionID: fixture.connectionID,
                    tabID: fixture.contextID,
                    workspaceID: fixture.workspace.id,
                    authority: authority
                )
                installHydratedWorktreeBindings([first], on: server)

                let staleRead = try await worktrees(readBy: reader, in: fixture)
                XCTAssertNil(staleRead, "\(reader)")
                let read = try await worktrees(readBy: reader, in: fixture)
                XCTAssertEqual(read, [first.worktreeRootPath], "\(reader)")
            }
        }

        /// A new Agent session in the tab leaves the stored checkout usable while it reads the same files: the
        /// main checkout, or the same worktree. It's refused while the session's worktrees are unknown, or
        /// when they list one root twice.
        @MainActor
        func testStoredCheckoutServesANewSessionThatReadsTheSameFiles() async throws {
            for reader in StoredCheckoutReader.allCases {
                for usesWorktree in [false, true] {
                    let label = "\(reader), worktree: \(usesWorktree)"
                    let root = try makeTemporaryRoot()
                    let binding = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                    let bindings = usesWorktree ? [binding] : []
                    let other = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                    let unclear: [AgentSessionWorktreeBindingState] = [.hydrated([other, binding]), .hydrated([binding, binding])]
                    let states: [AgentSessionWorktreeBindingState] = [.hydrated(bindings), .unhydrated] + (usesWorktree ? unclear : [])
                    for state in states {
                        let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: bindings)
                        Self.reassignAgentSession(of: fixture)
                        let server = fixture.window.mcpServer
                        server.agentWorktreeBindingStateProvider = { _, _ in state }
                        server.agentWorktreeBindingStateResolver = { _, _ in state }
                        let read = try await worktrees(readBy: reader, in: fixture)
                        XCTAssertEqual(read, state == states[0] ? bindings.map(\.worktreeRootPath) : nil, "\(label), \(state)")
                    }
                }
            }
        }

        /// A tab that changes while a stored or new checkout is being validated is noticed before the checkout
        /// is used or installed. A copy stored by a new bind in the meantime stays.
        @MainActor
        func testTabChangeDuringValidationIsNoticed() async throws {
            func movingTab() async throws -> (Fixture, AgentSessionWorktreeBinding, @MainActor () -> Void) {
                let root = try makeTemporaryRoot()
                let first = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                let second = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [first])
                return (fixture, first, { self.installHydratedWorktreeBindings([second], on: fixture.window.mcpServer) })
            }

            let (bind, _, moveDuringBind) = try await movingTab()
            let authority = try await bind.window.mcpServer.resolveFileToolAuthority(
                tabID: bind.contextID,
                workspaceID: bind.workspace.id
            )
            // The bind first suspends inside the validation, so this runs there.
            let move = Task { @MainActor in moveDuringBind() }
            let didBind = try await bind.window.mcpServer.performIfFileToolAuthorityIsCurrent(
                authority,
                tabID: bind.contextID,
                workspaceID: bind.workspace.id
            ) { XCTFail("A bind must not store a checkout the session left") }
            await move.value
            XCTAssertFalse(didBind)

            let (lookup, _, moveDuringLookup) = try await movingTab()
            await assertSuperseded {
                try await self.changing(moveDuringLookup) {
                    _ = try await lookup.window.mcpServer.resolveFileToolAuthority(
                        tabID: lookup.contextID,
                        workspaceID: lookup.workspace.id
                    )
                }
            }

            // The connection is bound again to the session's new worktree while the old copy is validated.
            let (rebound, first, moveDuringRebind) = try await movingTab()
            let server = rebound.window.mcpServer
            moveDuringRebind()
            let newer = try await server.resolveFileToolAuthority(tabID: rebound.contextID, workspaceID: rebound.workspace.id)
            installHydratedWorktreeBindings([first], on: server)
            await assertSuperseded {
                try await self.changing {
                    moveDuringRebind()
                    server.updateBoundFileToolAuthority(
                        connectionID: rebound.connectionID,
                        tabID: rebound.contextID,
                        workspaceID: rebound.workspace.id,
                        authority: newer
                    )
                } during: {
                    _ = try await server.requiredFileToolLookupContext(from: self.metadata(for: rebound))
                }
            }
            let kept = server.tabContextByConnectionID[rebound.connectionID]?.frozenFileToolAuthority
            XCTAssertNotNil(kept)
            XCTAssertEqual(kept?.sourceIdentity, newer.sourceIdentity)

            let (closing, _, _) = try await movingTab()
            await assertSuperseded {
                try await self.changing {
                    let manager = closing.window.workspaceManager
                    for index in manager.workspaces.indices {
                        manager.workspaces[index].composeTabs.removeAll { $0.id == closing.contextID }
                    }
                } during: {
                    _ = try await closing.window.mcpServer.requiredFileToolLookupContext(from: self.metadata(for: closing))
                }
            }

            // The new session reads the same worktree, whose folder is gone. It's told to try again, not that
            // the previous session's worktree is missing.
            let (missing, binding, _) = try await movingTab()
            await assertSuperseded {
                try await self.changing {
                    try? FileManager.default.removeItem(atPath: binding.worktreeRootPath)
                    Self.reassignAgentSession(of: missing)
                } during: {
                    _ = try await missing.window.mcpServer.requiredFileToolLookupContext(from: self.metadata(for: missing))
                }
            }
        }

        /// The selection saved by a tool has the workspace's paths, also when the session moves during the
        /// call. A `manage_selection` call that starts after the move is refused once.
        @MainActor
        func testSelectionChangeWhileTheSessionMoves() async throws {
            for (toolName, phase) in [
                (MCPWindowToolName.manageSelection, nil),
                (MCPWindowToolName.manageSelection, .manageSelectionIngressWait),
                (MCPWindowToolName.fileActions, .fileActionsPostMutationCatalog)
            ] as [(String, MCPToolExecutionHandlerPhase?)] {
                let label = "\(toolName), moves at: \(phase?.rawValue ?? "the start")"
                let root = try makeTemporaryRoot()
                let bindings = try (0 ..< 2).map { _ in
                    try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
                }
                let file = root.appendingPathComponent("Selected.swift").path
                var arguments: [String: Value] = ["op": .string("add"), "paths": .array([.string(file)])]
                if toolName == MCPWindowToolName.fileActions {
                    arguments = ["action": .string("create"), "path": .string(file), "content": .string("struct Selected {}")]
                } else {
                    for binding in bindings {
                        try "struct Selected {}".write(
                            toFile: binding.worktreeRootPath + "/Selected.swift", atomically: true, encoding: .utf8
                        )
                    }
                }
                let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [bindings[0]])
                let move = { @MainActor in self.installHydratedWorktreeBindings([bindings[1]], on: fixture.window.mcpServer) }
                if let phase {
                    try await changing(at: phase, move) { try await self.call(toolName, arguments, in: fixture) }
                } else {
                    move()
                    await assertScopeUnavailable { try await self.call(toolName, arguments, in: fixture) }
                    XCTAssertEqual(selection(in: fixture)?.selectedPaths, [], label)
                    try await call(toolName, arguments, in: fixture)
                }
                XCTAssertEqual(selection(in: fixture)?.selectedPaths, [file], label)
            }
        }

        /// The workspace folder can lie inside the worktree it's bound to. Its selected files and line ranges
        /// keep their paths, also when a tool creates a file.
        @MainActor
        func testSelectionInAFolderInsideItsWorktreeKeepsItsPaths() async throws {
            let (fixture, root) = try await makeNestedConnection(files: ["Selected.swift": "one\ntwo\nthree"])
            let file = root.appendingPathComponent("Selected.swift").path
            for (input, lines, savedLines) in [(file, 1 ... 2, 1 ... 2), ("Selected.swift", 2 ... 3, 1 ... 3)] {
                try await addLines(lines, of: input, in: fixture)
                let saved = selection(in: fixture)
                XCTAssertEqual(saved?.selectedPaths, [file], input)
                XCTAssertEqual(
                    saved?.slices, [file: [LineRange(start: savedLines.lowerBound, end: savedLines.upperBound)]], input
                )
            }

            let created = root.appendingPathComponent("Created.swift").path
            try await call(MCPWindowToolName.fileActions, [
                "action": .string("create"), "path": .string(created), "content": .string("one")
            ], in: fixture)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, [file, created])
            XCTAssertEqual(selection(in: fixture)?.slices, [file: [LineRange(start: 1, end: 3)]])
        }

        /// A read selects its file. If the workspace folder lies inside its worktree, the files that are already
        /// selected keep their paths, whether the read's file is one of them or a new one.
        @MainActor
        func testReadingASelectedFileKeepsBothWorkspacePaths() async throws {
            let names = ["A.swift", "B.swift", "C.swift"]
            let (fixture, root) = try await makeNestedConnection(
                files: Dictionary(uniqueKeysWithValues: names.map { ($0, "// \($0)") })
            )
            let paths = names.map { root.appendingPathComponent($0).path }
            // A read turns automatic code maps off, which would count as a change of its own.
            try await call(MCPWindowToolName.manageSelection, [
                "op": .string("clear"), "mode": .string("codemap_only")
            ], in: fixture)
            try await call(MCPWindowToolName.manageSelection, [
                "op": .string("set"), "mode": .string("full"), "paths": .array([.string("A.swift"), .string("B.swift")])
            ], in: fixture)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, Array(paths.prefix(2)))
            XCTAssertEqual(selection(in: fixture)?.codemapAutoEnabled, false)

            for (name, selected) in [("A.swift", Array(paths.prefix(2))), ("C.swift", paths)] {
                let value = try await call(MCPWindowToolName.readFile, ["path": .string(name)], in: fixture)
                let reply = try XCTUnwrap(value.decode(ToolResultDTOs.ReadFileReply.self))
                XCTAssertTrue(reply.content.contains("// \(name)"), reply.content)
                XCTAssertEqual(selection(in: fixture)?.selectedPaths, selected, "after reading \(name)")
            }
        }

        /// An older selection can have a file under both its workspace path and its path in the worktree. Reading the
        /// file again leaves both entries as they were.
        @MainActor
        func testReadingAFileSavedUnderBothItsPathsKeepsBothEntries() async throws {
            let (fixture, root) = try await makeNestedConnection(files: ["A.swift": "// A.swift"])
            let both = [root, root.deletingLastPathComponent()].map { $0.appendingPathComponent("A.swift").path }
            await fixture.window.selectionCoordinator.persistVirtualSelection(
                StoredSelection(selectedPaths: both, codemapAutoEnabled: false),
                for: WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID)
            )
            try await call(MCPWindowToolName.readFile, ["path": .string("A.swift")], in: fixture)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, both)
        }

        /// The workspace folder and its worktree can each have a file with the same name. A preview shows the one that
        /// its path selects.
        @MainActor
        func testPreviewShowsTheFileInsideAFolderThatLiesInItsWorktree() async throws {
            let (fixture, root) = try await makeNestedConnection(
                files: ["File.swift": "struct Outer {}", "w/File.swift": "struct Inner {}"]
            )
            let value = try await call(MCPWindowToolName.manageSelection, [
                "op": .string("preview"), "view": .string("content"),
                "paths": .array([.string(root.appendingPathComponent("w/File.swift").path)])
            ], in: fixture)
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.SelectionReply.self))
            XCTAssertEqual(reply.files?.count, 1)
            XCTAssertEqual(reply.blocks?.joined().contains("struct Inner {}"), true)
        }

        /// The context drawer has a row for each selected file. If a file in the workspace folder and one at the top of
        /// its worktree have the same name, a row shows its own lines, and clearing them leaves the other file alone.
        @MainActor
        func testDrawerRowsOfFilesWithTheSameNameStaySeparate() async throws {
            let (fixture, root) = try await makeNestedConnection(
                files: ["File.swift": "one\ntwo", "w/File.swift": "one\ntwo"]
            )
            let top = root.appendingPathComponent("File.swift").path
            let inFolder = root.appendingPathComponent("w/File.swift").path
            try await addLines(1 ... 1, of: top, in: fixture)
            try await call(MCPWindowToolName.manageSelection, [
                "op": .string("add"), "paths": .array([.string(inFolder)])
            ], in: fixture)
            let lookup = await fixture.window.mcpServer.resolveFileToolLookupContext(from: metadata(for: fixture))
            let model = try await AgentContextExportResolver.resolveModel(
                source: AgentContextExportSource(
                    workspaceID: fixture.workspace.id, tabID: fixture.contextID, promptText: "",
                    selection: XCTUnwrap(selection(in: fixture)), selectedMetaPromptIDs: [], tabName: nil,
                    activeAgentSessionID: UUID(),
                    worktreeBindings: XCTUnwrap(lookup.bindingProjection).boundRootsForMetadata.map(\.binding)
                ),
                store: fixture.window.workspaceFileContextStore, filePathDisplay: .relative, codeMapUsage: .none
            )
            // The path in the worktree of the file in the folder is also the workspace path of the one at the top.
            let row = try XCTUnwrap(model.rows.first { $0.physicalPath == top })
            XCTAssertNil(row.lineRanges)

            try await addLines(2 ... 2, of: inFolder, in: fixture)
            _ = try await fixture.window.selectionCoordinator.clearSlicesInSelection(
                checkoutPaths: [XCTUnwrap(row.physicalPath)],
                for: WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: fixture.contextID),
                expectedCurrentSelection: XCTUnwrap(selection(in: fixture)),
                lookupContext: lookup
            )
            XCTAssertEqual(selection(in: fixture)?.slices, [top: [LineRange(start: 1, end: 1)]])
        }

        /// A tab whose worktree folder is gone can still drop its whole selection. Everything that needs a file
        /// is refused.
        @MainActor
        func testMissingWorktreeStillAllowsClearingTheSelection() async throws {
            let root = try makeTemporaryRoot()
            let binding = try worktreeBinding(logicalRoot: root, worktreeRoot: makeTemporaryRoot())
            try "struct Selected {}".write(
                toFile: binding.worktreeRootPath + "/Selected.swift", atomically: true, encoding: .utf8
            )
            let file = root.appendingPathComponent("Selected.swift").path
            let fixture = try await makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [binding])
            let tool = MCPWindowToolName.manageSelection
            try await call(tool, ["op": .string("add"), "paths": .array([.string(file)])], in: fixture)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, [file])

            try FileManager.default.removeItem(atPath: binding.worktreeRootPath)
            await assertScopeUnavailable { try await self.call(tool, ["op": .string("get")], in: fixture) }
            await assertScopeUnavailable {
                try await self.call(tool, ["op": .string("clear"), "mode": .string("codemap_only")], in: fixture)
            }
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, [file])
            try await call(tool, ["op": .string("clear")], in: fixture)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, [])
        }

        /// After a client's window switches workspaces, each call is refused with the bind that renews the client's
        /// file access. That holds for a tab with an Agent session, which a switch unloads, and for a binding made
        /// by `select_tab`, which stores no file access.
        @MainActor
        func testAnOutdatedBindingAsksForANewBind() async throws {
            let rows: [(hasSession: Bool, storesAccess: Bool, afterReturn: AnswerAfterReturn)] = [
                // The switch replaced the ticket that the binding stored.
                (false, true, .refused),
                // Without a stored ticket, the binding is current again.
                (false, false, .works),
                // Refused, unless the session's unload dropped the stored access. Then it's like the next row.
                (true, true, .refusedOrWorks),
                // The binding is current again here too, and the first read loads the session and answers.
                (true, false, .works)
            ]
            for row in rows {
                try await assertAnOutdatedBindingAsksForANewBind(
                    hasSession: row.hasSession, storesAccess: row.storesAccess, afterReturn: row.afterReturn
                )
            }
        }

        @MainActor
        private func assertAnOutdatedBindingAsksForANewBind(
            hasSession: Bool, storesAccess: Bool, afterReturn: AnswerAfterReturn
        ) async throws {
            let binding = "session: \(hasSession), stored access: \(storesAccess)"
            let root = try makeTemporaryRoot()
            let otherRoot = try makeTemporaryRoot()
            let file = root.appendingPathComponent("Shared.txt")
            let otherFile = otherRoot.appendingPathComponent("Shared.txt")
            let content = "text of the bound workspace"
            let otherContent = "text of the other workspace"
            try content.write(to: file, atomically: true, encoding: .utf8)
            try otherContent.write(to: otherFile, atomically: true, encoding: .utf8)

            let tab = ComposeTabState(
                name: "Bound", activeAgentSessionID: hasSession ? UUID() : nil,
                selection: StoredSelection(selectedPaths: [file.path])
            )
            let shownTab = ComposeTabState(name: "Shown")
            let otherTab = ComposeTabState(name: "Other", selection: StoredSelection(selectedPaths: [otherFile.path]))
            let fixture = try await makeFixture(
                workspace: WorkspaceModel(
                    name: "Bound", repoPaths: [root.path], composeTabs: [tab, shownTab],
                    activeComposeTabID: hasSession ? shownTab.id : tab.id
                ),
                contextID: tab.id
            )
            let session = installWorktreeBindingHydration(on: fixture.window.mcpServer)
            let manager = fixture.window.workspaceManager
            let other = WorkspaceModel(
                name: "Other", repoPaths: [otherRoot.path], composeTabs: [otherTab], activeComposeTabID: otherTab.id
            )
            manager.workspaces.append(other)
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await fixture.window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await fixture.window.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            // The permission check lets only a verified client edit files.
            let network = ServerNetworkManager.shared
            await network.debugSetDomainPeerIdentityForTesting(
                connectionID: connection.connectionID,
                identity: .verified(processID: Int(getpid()), fingerprint: "test:verified:outdated-binding")
            )
            addTeardownBlock {
                await network.debugSetDomainPeerIdentityForTesting(connectionID: connection.connectionID, identity: nil)
                await connection.cleanup()
            }

            func show(_ workspaceID: UUID) async throws {
                let workspace = try XCTUnwrap(manager.workspaces.first { $0.id == workspaceID })
                let result = await manager.switchWorkspace(to: workspace, saveState: false, reason: "outdated-binding-test")
                XCTAssertTrue(result.didSwitch, result.message ?? "")
                session.value = .unhydrated
            }
            let calls: [(tool: String, arguments: [String: Value])] = [
                (MCPWindowToolName.readFile, ["path": .string("Shared.txt")]),
                (MCPWindowToolName.manageSelection, [
                    "op": .string("get"), "view": .string("files"), "path_display": .string("full")
                ]),
                (MCPWindowToolName.applyEdits, [
                    "path": .string("Shared.txt"), "search": .string("text"), "replace": .string("edited")
                ]),
                (MCPWindowToolName.fileActions, [
                    "action": .string("create"), "path": .string("Created.txt"), "content": .string("created")
                ])
            ]
            // These find no repository after the new bind, because the fixture's folders aren't checkouts.
            let repositoryCalls: [(tool: String, arguments: [String: Value])] = [
                (MCPWindowToolName.git, ["op": .string("status")]),
                (MCPWindowToolName.manageWorktree, ["op": .string("list")])
            ]
            // These throw their refusal, which carries no code.
            let throwingTools: Set = [MCPWindowToolName.manageSelection, MCPWindowToolName.git, MCPWindowToolName.manageWorktree]
            // The reply's text and its top-level fields.
            func send(_ call: (tool: String, arguments: [String: Value])) async throws -> (text: String, fields: [String: Any]) {
                let arguments = call.arguments.merging(["_rawJSON": .bool(true)]) { $1 }
                let text = try await toolText(connection.client.callTool(name: call.tool, arguments: arguments))
                let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                return try (text, XCTUnwrap(fields, "\(call.tool): \(text)"))
            }
            func assertEveryCallAsksForANewBind(_ shown: String) async throws {
                for call in calls + repositoryCalls {
                    let (text, fields) = try await send(call)
                    let label = "\(call.tool), \(binding), \(shown) shown: \(text)"
                    let guidance = fields.values.compactMap { $0 as? String }.joined(separator: "\n")
                    XCTAssertTrue(guidance.contains(bindCall(for: tab.id)), label)
                    XCTAssertFalse(guidance.contains("worktree"), label)
                    XCTAssertFalse(text.contains(otherContent) || text.contains(otherRoot.lastPathComponent), label)
                    guard !throwingTools.contains(call.tool) else { continue }
                    XCTAssertEqual(fields["error_code"] as? String, "workspace_binding_outdated", label)
                    XCTAssertEqual(fields["retryable"] as? Bool, false, label)
                }
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), content, "\(binding), \(shown)")
                XCTAssertEqual(
                    try FileManager.default.contentsOfDirectory(atPath: root.path), ["Shared.txt"], "\(binding), \(shown)"
                )
            }
            func readSharedFile() async throws -> ToolResultDTOs.ReadFileReply {
                let read = try await readFile("Shared.txt", over: connection)
                XCTAssertFalse(read.content.contains(otherContent), binding)
                return read
            }
            func assertTheOtherWorkspaceIsUntouched() throws {
                XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), otherContent, binding)
                XCTAssertEqual(
                    try FileManager.default.contentsOfDirectory(atPath: otherRoot.path), ["Shared.txt"], binding
                )
            }

            if storesAccess {
                let bound = try await bindContext(tab.id, over: connection)
                XCTAssertEqual(bound.changed, true, bound.error ?? binding)
            } else {
                let selected = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                    "action": .string("select_tab"), "tab": .string(tab.id.uuidString)
                ])
                XCTAssertNotEqual(selected.isError, true, toolText(selected))
            }
            try await show(other.id)
            try await assertEveryCallAsksForANewBind("other workspace")
            try assertTheOtherWorkspaceIsUntouched()
            try await show(fixture.workspace.id)
            switch afterReturn {
            case .refused:
                try await assertEveryCallAsksForANewBind("bound workspace")
            case .works:
                let read = try await readSharedFile()
                XCTAssertTrue(read.content.contains(content), "\(binding): \(read.errorMessage ?? read.content)")
            case .refusedOrWorks:
                let read = try await readSharedFile()
                if let errorCode = read.errorCode {
                    XCTAssertEqual(errorCode, "workspace_binding_outdated", "\(binding): \(read.errorMessage ?? "")")
                    XCTAssertEqual(read.content, "", binding)
                } else {
                    XCTAssertTrue(read.content.contains(content), "\(binding): \(read.content)")
                }
            }

            let rebound = try await bindContext(tab.id, over: connection)
            XCTAssertNil(rebound.errorCode, rebound.error ?? binding)
            XCTAssertEqual(rebound.changed, false, binding)
            XCTAssertEqual(selection(in: fixture)?.selectedPaths, [file.path], binding)
            let read = try await readFile("Shared.txt", over: connection)
            XCTAssertTrue(read.content.contains(content), "\(binding): \(read.errorMessage ?? read.content)")
            for call in calls {
                let (text, fields) = try await send(call)
                XCTAssertNil(fields["error"], "\(call.tool), \(binding): \(text)")
                if call.tool == MCPWindowToolName.manageSelection {
                    XCTAssertTrue(text.contains(root.lastPathComponent), "\(binding): \(text)")
                }
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "edited of the bound workspace", binding)
            XCTAssertEqual(
                try String(contentsOf: root.appendingPathComponent("Created.txt"), encoding: .utf8), "created", binding
            )
            try assertTheOtherWorkspaceIsUntouched()
        }

        /// A window can switch workspaces while a call waits for its tab's Agent session to load. The client then
        /// has to bind the tab again, whether the call's lookup fails because of the switch or not. An entry point
        /// that throws gives that refusal, and one that answers with a lookup gives a closed one.
        @MainActor
        func testASwitchWhileASessionLoadsAsksForANewBind() async throws {
            func switchingWhileTheSessionLoads() async throws -> (fixture: Fixture, other: WorkspaceModel) {
                let (fixture, other) = try await makeBoundFixtureWithOtherWorkspace(activeAgentSessionID: UUID())
                let manager = fixture.window.workspaceManager
                installWorktreeBindingHydration(on: fixture.window.mcpServer) {
                    _ = await manager.switchWorkspace(to: other, saveState: false, reason: "outdated-binding-test")
                }
                return (fixture, other)
            }

            for readsFiles in [true, false] {
                let (fixture, other) = try await switchingWhileTheSessionLoads()
                await assertRefused(as: .bindingOutdated(contextID: fixture.contextID), {
                    if readsFiles {
                        _ = try await fixture.window.mcpServer.requiredFileToolLookupContext(from: self.metadata(for: fixture))
                    } else {
                        try await self.call(MCPWindowToolName.manageSelection, ["op": .string("get")], in: fixture)
                    }
                }, file: #filePath, line: #line)
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, other.id)
            }
            for reader in [StoredCheckoutReader.oracle, .selectionReply] {
                let (fixture, other) = try await switchingWhileTheSessionLoads()
                let read = try await worktrees(
                    readBy: reader, in: fixture, refusedAs: .bindingOutdated(contextID: fixture.contextID)
                )
                XCTAssertNil(read, "\(reader)")
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, other.id, "\(reader)")
            }
        }

        /// A window that returns to the tab's workspace names it as active before it unloads the other workspace's
        /// roots. A call in between is refused, also when the return was cancelled.
        @MainActor
        func testACallBeforeTheOtherRootsAreUnloadedAsksForANewBind() async throws {
            for isCancelled in [false, true] {
                let (fixture, other) = try await makeBoundFixtureWithOtherWorkspace()
                let manager = fixture.window.workspaceManager
                let store = fixture.window.promptManager.workspaceFileContextStore
                let left = await manager.switchWorkspace(to: other, saveState: false, reason: "outdated-binding-test")
                XCTAssertTrue(left.didSwitch, left.message ?? "")
                let otherRoots = await store.rootRefs(scope: .visibleWorkspace)
                var calls = 0
                manager.setWorkspaceSwitchReadinessDidInvalidateHandlerForTesting {
                    // A cancelled return goes on to the system workspace.
                    guard manager.activeWorkspaceID == fixture.workspace.id else { return }
                    calls += 1
                    if isCancelled {
                        await manager.cancelCurrentWorkspaceSwitchAndReturnToSystem()
                    }
                    let roots = await store.rootRefs(scope: .visibleWorkspace)
                    XCTAssertEqual(roots, otherRoots)
                    await self.assertRefused(as: .bindingOutdated(contextID: fixture.contextID), {
                        try await self.call(MCPWindowToolName.manageSelection, ["op": .string("get")], in: fixture)
                    }, file: #filePath, line: #line)
                }
                addTeardownBlock { @MainActor in
                    manager.setWorkspaceSwitchReadinessDidInvalidateHandlerForTesting(nil)
                }

                let bound = try XCTUnwrap(manager.workspaces.first { $0.id == fixture.workspace.id })
                let returned = await manager.switchWorkspace(to: bound, saveState: false, reason: "outdated-binding-test")
                XCTAssertEqual(returned.didSwitch, !isCancelled, returned.message ?? "")
                XCTAssertEqual(calls, 1)
            }
        }

        /// A worktree scope saved with its tab restores in a new window, so reads through the tab
        /// come from the worktree with no projection left from before the save. A saved scope that
        /// doesn't decode keeps that tab and its siblings, and the tab's reads are refused rather
        /// than served from the main checkout.
        @MainActor
        func testRestoredTabScopePreservesCheckoutAuthority() async throws {
            let root = try makeTemporaryRoot()
            let worktreeRoot = try makeTemporaryRoot()
            let sentinelPath = root.appendingPathComponent("scope-sentinel.txt").path
            let mainSentinel = "restored-scope-main-checkout"
            let worktreeSentinel = "restored-scope-worktree"
            try mainSentinel.write(toFile: sentinelPath, atomically: true, encoding: .utf8)
            try worktreeSentinel.write(
                to: worktreeRoot.appendingPathComponent("scope-sentinel.txt"),
                atomically: true,
                encoding: .utf8
            )
            let scopedTabID = UUID()
            let malformedTabID = UUID()
            let siblingTabID = UUID()
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: worktreeRoot)
            let savedBytes = try JSONEncoder().encode(WorkspaceModel(
                name: "Authority",
                repoPaths: [root.path],
                composeTabs: [
                    ComposeTabState(id: scopedTabID, name: "Scoped", worktreeScope: .bound([binding])),
                    ComposeTabState(id: malformedTabID, name: "Malformed", worktreeScope: .bound([binding])),
                    ComposeTabState(id: siblingTabID, name: "Sibling")
                ],
                activeComposeTabID: siblingTabID
            ))
            // A saved scope with an empty binding list is malformed.
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: savedBytes) as? [String: Any])
            var savedTabs = try XCTUnwrap(document["composeTabs"] as? [[String: Any]])
            savedTabs[1]["worktreeScope"] = ["state": "bound", "bindings": [Any]()]
            document["composeTabs"] = savedTabs
            let restored = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: JSONSerialization.data(withJSONObject: document)
            )
            XCTAssertEqual(restored.composeTabs.map(\.id), [scopedTabID, malformedTabID, siblingTabID])
            XCTAssertEqual(restored.composeTabs[1].worktreeScope, .unavailable)

            let fixture = try await makeFixture(workspace: restored, contextID: scopedTabID)
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            let store = fixture.window.promptManager.workspaceFileContextStore
            addTeardownBlock {
                await WorkspaceRootBindingProjectionMaterializer(store: store).release(sessionID: scopedTabID)
            }
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await fixture.window.mcpServer.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await fixture.window.mcpServer.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let refused = try await readFile(sentinelPath, contextID: malformedTabID, over: connection)
            XCTAssertEqual(refused.errorCode, "workspace_authority_unavailable")
            XCTAssertFalse(refused.content.contains(mainSentinel), refused.content)

            let bound = try await bindContext(scopedTabID, over: connection)
            XCTAssertNil(bound.errorCode, bound.error ?? "")
            let read = try await readFile(sentinelPath, over: connection)
            XCTAssertNil(read.errorCode, read.errorMessage ?? "")
            XCTAssertTrue(read.content.contains(worktreeSentinel), read.content)
            XCTAssertFalse(read.content.contains(mainSentinel), read.content)
        }

        /// An Agent review launched from a tab with its own worktree scope freezes that scope as
        /// its packaging source: the frozen lookup reads the worktree under the tab's ownership,
        /// the source carries the scope's bindings, and no Agent session is recorded as provenance.
        @MainActor
        func testScopedTabReviewLaunchSourceFreezesTabWorktree() async throws {
            let root = try makeTemporaryRoot()
            let worktreeRoot = try makeTemporaryRoot()
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: worktreeRoot)
            let scopedTabID = UUID()
            let fixture = try await makeFixture(
                workspace: WorkspaceModel(
                    name: "Authority",
                    repoPaths: [root.path],
                    composeTabs: [ComposeTabState(id: scopedTabID, name: "Scoped", worktreeScope: .bound([binding]))],
                    activeComposeTabID: scopedTabID
                ),
                contextID: scopedTabID
            )
            let store = fixture.window.promptManager.workspaceFileContextStore
            addTeardownBlock {
                await WorkspaceRootBindingProjectionMaterializer(store: store).release(sessionID: scopedTabID)
            }
            let launch = AgentRunOracleReviewLaunchSnapshot(
                route: .explicitTabContext,
                windowID: fixture.window.windowID,
                workspaceID: fixture.workspace.id,
                tabID: scopedTabID,
                selectionRevision: fixture.window.workspaceManager.selectionRevisionForMCP(
                    workspaceID: fixture.workspace.id,
                    tabID: scopedTabID
                ),
                promptText: "",
                selection: StoredSelection(),
                sourceAgentSessionID: nil,
                routedRunID: nil
            )

            let source = await fixture.window.mcpServer.testCaptureAgentRunOracleReviewSource(
                snapshot: launch,
                targetWindow: fixture.window
            )

            guard case let .captured(captured) = source else {
                return XCTFail("Expected a captured review source, got \(source)")
            }
            let physicalPath = captured.lookupContext.translateInputPath(
                root.appendingPathComponent("review-source.swift").path
            )
            XCTAssertEqual(
                URL(fileURLWithPath: physicalPath).resolvingSymlinksInPath().deletingLastPathComponent().path,
                worktreeRoot.resolvingSymlinksInPath().path
            )
            XCTAssertEqual(captured.lookupContext.bindingProjection?.sessionID, scopedTabID)
            XCTAssertEqual(captured.sourceWorktreeBindings, [binding])
            XCTAssertNil(captured.sourceAgentSessionID)
        }

        /// The logical file tree can't show a path that exists only in a tab's worktree, so when a
        /// worktree-scoped tab is the visible tab, an MCP snapshot keeps the tab's stored selection
        /// instead of capturing and flushing the file tree's. That holds for an unreadable scope too.
        @MainActor
        func testVisibleScopedTabSnapshotKeepsStoredWorktreeSelection() async throws {
            let root = try makeTemporaryRoot()
            let worktreeRoot = try makeTemporaryRoot()
            try "worktree".write(
                to: worktreeRoot.appendingPathComponent("worktree-only.swift"),
                atomically: true,
                encoding: .utf8
            )
            let storedSelection = StoredSelection(
                selectedPaths: [root.appendingPathComponent("worktree-only.swift").path]
            )
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: worktreeRoot)
            for scope: ComposeTabWorktreeScope in [.bound([binding]), .unavailable] {
                let scopedTabID = UUID()
                let fixture = try await makeFixture(
                    workspace: WorkspaceModel(
                        name: "Authority",
                        repoPaths: [root.path],
                        composeTabs: [ComposeTabState(
                            id: scopedTabID,
                            name: "Scoped",
                            worktreeScope: scope,
                            selection: storedSelection
                        )],
                        activeComposeTabID: scopedTabID
                    ),
                    contextID: scopedTabID
                )

                let snapshot = try fixture.window.mcpServer.makeTabContextSnapshot(
                    tabID: scopedTabID,
                    workspaceID: fixture.workspace.id,
                    windowID: fixture.window.windowID,
                    runID: nil,
                    explicitlyBound: true,
                    captureActiveUIState: true,
                    flushActiveSelection: true
                )

                XCTAssertEqual(snapshot.selection, storedSelection, "\(scope)")
            }
        }

        /// A fork of a worktree-scoped tab owns its own projection of the same worktree. Closing the
        /// source releases the source's ownership of the worktree root, and a lookup for the source
        /// still in flight at the close can't install it again. The fork's authority, captured
        /// before the close, still validates, and the fork keeps reading the worktree.
        @MainActor
        func testClosingScopedTabRevokesItsAuthorityWithoutRevokingFork() async throws {
            let root = try makeTemporaryRoot()
            let worktreeRoot = try makeTemporaryRoot()
            let sentinelPath = root.appendingPathComponent("fork-sentinel.txt").path
            let mainSentinel = "fork-scope-main-checkout"
            let worktreeSentinel = "fork-scope-worktree"
            try mainSentinel.write(toFile: sentinelPath, atomically: true, encoding: .utf8)
            try worktreeSentinel.write(
                to: worktreeRoot.appendingPathComponent("fork-sentinel.txt"),
                atomically: true,
                encoding: .utf8
            )
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: worktreeRoot)
            let sourceTabID = UUID()
            let visibleTabID = UUID()
            let fixture = try await makeFixture(
                workspace: WorkspaceModel(
                    name: "Authority",
                    repoPaths: [root.path],
                    composeTabs: [
                        ComposeTabState(id: visibleTabID, name: "Visible"),
                        ComposeTabState(id: sourceTabID, name: "Scoped", worktreeScope: .bound([binding]))
                    ],
                    activeComposeTabID: visibleTabID
                ),
                contextID: sourceTabID
            )
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            let server = fixture.window.mcpServer
            let manager = fixture.window.workspaceManager
            let store = fixture.window.promptManager.workspaceFileContextStore
            try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
            let toolsEnabled = await server.setWindowToolsEnabled(true)
            XCTAssertTrue(toolsEnabled)
            addTeardownBlock { @MainActor in
                _ = await server.setWindowToolsEnabled(false)
            }
            let connection = try await makeProductionMCPConnection()
            addTeardownBlock { await connection.cleanup() }

            let forked = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                "action": .string("create_tab"),
                "mode": .string("fork"),
                "source_tab": .string(sourceTabID.uuidString),
                "bind": .bool(false)
            ])
            XCTAssertNotEqual(forked.isError, true, toolText(forked))
            let forkTab = try XCTUnwrap(manager.activeWorkspace?.composeTabs.first {
                $0.id != visibleTabID && $0.id != sourceTabID
            })
            addTeardownBlock {
                await WorkspaceRootBindingProjectionMaterializer(store: store).release(sessionID: forkTab.id)
            }
            XCTAssertEqual(forkTab.worktreeScope, .bound([binding]))
            XCTAssertNil(forkTab.activeAgentSessionID)

            let sourceAuthority = try await server.resolveFileToolAuthority(
                tabID: sourceTabID,
                workspaceID: fixture.workspace.id
            )
            XCTAssertEqual(sourceAuthority.lookupContext.bindingProjection?.sessionID, sourceTabID)
            let forkAuthority = try await server.resolveFileToolAuthority(
                tabID: forkTab.id,
                workspaceID: fixture.workspace.id
            )
            XCTAssertEqual(forkAuthority.lookupContext.bindingProjection?.sessionID, forkTab.id)
            let gate = RootHydrationSuspensionGate()
            try server.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: sourceTabID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID
            )
            server.setBeforeFileToolLookupContextResolutionForTesting { await gate.hold() }
            addTeardownBlock { @MainActor in
                server.setBeforeFileToolLookupContextResolutionForTesting(nil)
                await gate.release()
            }
            let lateLookup = Task { @MainActor in
                try await server.requiredFileToolLookupContext(from: self.metadata(for: fixture))
            }
            await gate.waitUntilHeld()

            let closed = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                "action": .string("close_tab"),
                "tab": .string(sourceTabID.uuidString)
            ])
            XCTAssertNotEqual(closed.isError, true, toolText(closed))
            XCTAssertNil(manager.composeTab(with: sourceTabID))

            func sourceOwnedRoots() async -> [WorkspaceRootRecord]? {
                await store.installedSessionWorktreeRoots(
                    ownerID: sourceTabID,
                    bindingFingerprint: AgentWorkspaceLookupContextSource.worktreeBindingFingerprint([binding]),
                    physicalRootPaths: [worktreeRoot.path]
                )
            }
            let rootsAfterClose = await sourceOwnedRoots()
            XCTAssertNil(rootsAfterClose, "Closing the scoped tab must release its worktree root")
            await gate.release()
            let lateResult = await lateLookup.result
            if case .success = lateResult {
                XCTFail("A lookup for the closed tab must not complete")
            }
            let rootsAfterLateLookup = await sourceOwnedRoots()
            XCTAssertNil(rootsAfterLateLookup, "A late lookup reinstalled the closed tab's worktree root")

            let prompt = fixture.window.promptManager
            let token = prompt.setComposeTabsRemovalPreflight { _, _, _ in
                .abort(.init(stage: .requiredSessionFlush, tabID: forkTab.id, message: "Save failed"))
            }
            let refused = try await connection.client.callTool(name: "manage_workspaces", arguments: [
                "action": .string("close_tab"),
                "allow_active": .bool(true),
                "tab": .string(forkTab.id.uuidString)
            ])
            prompt.removeComposeTabsRemovalPreflight(token)
            XCTAssertTrue(refused.isError == true && toolText(refused).contains("Save failed"), "Report the refused close to the client")
            XCTAssertNotNil(manager.composeTab(with: forkTab.id))

            do {
                try await forkAuthority.validate(workspaceManager: manager, store: store)
            } catch {
                XCTFail("Closing the source revoked the fork's authority: \(error)")
            }

            let forkRead = try await readFile(sentinelPath, contextID: forkTab.id, over: connection)
            XCTAssertNil(forkRead.errorCode, forkRead.errorMessage ?? "")
            XCTAssertTrue(forkRead.content.contains(worktreeSentinel), forkRead.content)
            XCTAssertFalse(forkRead.content.contains(mainSentinel), forkRead.content)
        }

        @MainActor
        func testGenuinelyRootlessBindProducesExplicitEmptyAuthority() async throws {
            let fixture = try await makeFixture(rootPaths: [])
            let authority = try await fixture.window.mcpServer.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )

            XCTAssertTrue(authority.rootCatalogSnapshot.isGenuinelyRootless)
            XCTAssertEqual(authority.lookupContext.bindingProjection, nil)
        }

        func testFileTreeReadinessFailureIsTypedAndRetryable() throws {
            let value = try failureValue(tool: MCPWindowToolName.getFileTree, args: ["type": .string("roots")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.FileTreeDTO.self))
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
            XCTAssertEqual(reply.retryAfterMilliseconds, 1000)
        }

        func testReadFileReadinessFailurePreservesRequestedPath() throws {
            let value = try failureValue(tool: MCPWindowToolName.readFile, args: ["path": .string("README.md")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.ReadFileReply.self))
            XCTAssertEqual(reply.displayPath, "README.md")
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
        }

        func testFileSearchReadinessFailureIsTypedAndEmpty() throws {
            let value = try failureValue(tool: MCPWindowToolName.search, args: ["pattern": .string("needle")])
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.SearchResultDTO.self))
            XCTAssertEqual(reply.totalMatches, 0)
            XCTAssertEqual(reply.errorCode, "workspace_authority_timeout")
            XCTAssertEqual(reply.retryable, true)
        }

        func testCodeStructureReadinessFailurePrecedesProjection() throws {
            let value = try failureValue(
                tool: MCPWindowToolName.getCodeStructure,
                args: ["paths": .array([.string("Sources")])]
            )
            let reply = try XCTUnwrap(value.decode(ToolResultDTOs.CodeStructureReplyDTO.self))
            XCTAssertEqual(reply.status, .unavailable)
            XCTAssertEqual(reply.issues.map(\.code), ["workspace_authority_timeout"])
            XCTAssertEqual(reply.issues.map(\.retryable), [true])
            XCTAssertEqual(reply.files, [])
        }

        /// A client can't get past an outdated binding by repeating a read. Each read reply gives the bind that helps
        /// and doesn't advise a retry.
        func testReadRepliesForAnOutdatedBindingAreFinal() throws {
            let contextID = UUID()
            let failure = MCPServerViewModel.FileToolAuthorityFailure.bindingOutdated(contextID: contextID)
            func reply<Reply: Decodable>(_ tool: String, as type: Reply.Type) throws -> Reply {
                try XCTUnwrap(failureValue(tool: tool, args: [:], failure: failure).decode(type), tool)
            }
            let read = try reply(MCPWindowToolName.readFile, as: ToolResultDTOs.ReadFileReply.self)
            let search = try reply(MCPWindowToolName.search, as: ToolResultDTOs.SearchResultDTO.self)
            let tree = try reply(MCPWindowToolName.getFileTree, as: ToolResultDTOs.FileTreeDTO.self)
            let structure = try reply(MCPWindowToolName.getCodeStructure, as: ToolResultDTOs.CodeStructureReplyDTO.self)

            // The code-structure text drops its retry line only when the issue itself isn't retryable.
            let issue = try XCTUnwrap(structure.issues.first)
            let replies: [(tool: String, code: String?, retryable: Bool?, delay: Int?, guidance: String?)] = [
                ("read_file", read.errorCode, read.retryable, read.retryAfterMilliseconds, read.errorMessage),
                ("file_search", search.errorCode, search.retryable, search.retryAfterMilliseconds, search.suggestion),
                ("get_file_tree", tree.errorCode, tree.retryable, tree.retryAfterMilliseconds, tree.tree),
                ("get_code_structure", issue.code, issue.retryable, issue.retryAfterMilliseconds, issue.message)
            ]
            for reply in replies {
                XCTAssertEqual(reply.code, "workspace_binding_outdated", reply.tool)
                XCTAssertEqual(reply.retryable, false, reply.tool)
                XCTAssertNil(reply.delay, reply.tool)
                XCTAssertEqual(reply.guidance?.contains(bindCall(for: contextID)), true, reply.tool)
            }
            XCTAssertEqual(structure.retry?.retryable, false)
            // The other note would blame a worktree that the tab may not have.
            XCTAssertEqual(tree.note, "Workspace authority unavailable")
        }

        private func failureValue(
            tool: String,
            args: [String: Value],
            failure: MCPServerViewModel.FileToolAuthorityFailure = .timedOut
        ) throws -> Value {
            try MCPFileToolProvider.authorityFailureValue(
                toolName: tool,
                args: args,
                failure: failure
            )
        }

        /// The `bind_context` arguments that a refusal quotes for `contextID`.
        private func bindCall(for contextID: UUID) -> String {
            #"{"op":"bind","context_id":"\#(contextID.uuidString)"}"#
        }

        /// Binds a connection to a background tab whose Agent session reads through `bindings`. The active
        /// tab's saves can refresh its connections at any time, so it can't show what a stored checkout does.
        @MainActor
        private func makeBackgroundAgentConnection(
            root: URL,
            sessionID: UUID,
            bindings: [AgentSessionWorktreeBinding]
        ) async throws -> Fixture {
            let agentTab = ComposeTabState(name: "Agent", activeAgentSessionID: sessionID)
            let activeTab = ComposeTabState(name: "Active")
            let fixture = try await makeFixture(
                workspace: WorkspaceModel(
                    name: "Authority",
                    repoPaths: [root.path],
                    composeTabs: [agentTab, activeTab],
                    activeComposeTabID: activeTab.id
                ),
                contextID: agentTab.id
            )
            let previousWindows = WindowStatesManager.shared.allWindows
            WindowStatesManager.shared.allWindows = [fixture.window]
            addTeardownBlock { @MainActor in
                WindowStatesManager.shared.allWindows = previousWindows
            }
            let server = fixture.window.mcpServer
            installHydratedWorktreeBindings(bindings, on: server)
            let authority = try await server.resolveFileToolAuthority(
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id
            )
            try server.bindTabForConnection(
                connectionID: fixture.connectionID,
                clientName: nil,
                tabID: fixture.contextID,
                workspaceID: fixture.workspace.id,
                windowID: fixture.window.windowID,
                frozenFileToolAuthority: authority
            )
            return fixture
        }

        /// Binds a connection to a workspace folder `w` that lies inside its own worktree. `files` are written to the
        /// worktree.
        @MainActor
        private func makeNestedConnection(files: [String: String]) async throws -> (fixture: Fixture, root: URL) {
            let worktree = try makeTemporaryRoot()
            let root = worktree.appendingPathComponent("w", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (path, content) in files {
                try content.write(to: worktree.appendingPathComponent(path), atomically: true, encoding: .utf8)
            }
            let binding = worktreeBinding(logicalRoot: root, worktreeRoot: worktree)
            return try await (makeBackgroundAgentConnection(root: root, sessionID: UUID(), bindings: [binding]), root)
        }

        @MainActor
        private func addLines(_ lines: ClosedRange<Int>, of path: String, in fixture: Fixture) async throws {
            try await call(MCPWindowToolName.manageSelection, [
                "op": .string("add"),
                "slices": .array([.object([
                    "path": .string(path),
                    "ranges": .array([.object(["start_line": .int(lines.lowerBound), "end_line": .int(lines.upperBound)])])
                ])])
            ], in: fixture)
        }

        /// Calls a window tool over the fixture's connection.
        @MainActor
        @discardableResult
        private func call(
            _ toolName: String,
            _ arguments: [String: Value],
            as metadata: MCPServerViewModel.RequestMetadata? = nil,
            in fixture: Fixture
        ) async throws -> Value {
            let server = fixture.window.mcpServer
            server.setRequestMetadataOverrideForTesting(metadata ?? self.metadata(for: fixture))
            defer { server.setRequestMetadataOverrideForTesting(nil) }
            let tools = await server.windowMCPTools
            let tool = try XCTUnwrap(tools.first { $0.name == toolName })
            return try await tool(arguments)
        }

        @MainActor
        private func selection(in fixture: Fixture) -> StoredSelection? {
            fixture.window.workspaceManager.composeTab(with: fixture.contextID)?.selection
        }

        /// Runs `change` when `operation` reaches `phase`: by default when it starts to validate a checkout,
        /// after its earlier checks.
        @MainActor
        private func changing(
            at phase: MCPToolExecutionHandlerPhase = .fileToolAuthorityValidation,
            _ change: @escaping @MainActor () -> Void,
            during operation: @MainActor () async throws -> Void
        ) async throws {
            MCPToolExecutionHandlerPhaseContext.setTestSink { snapshot in
                guard snapshot.phase == phase, snapshot.transition == .started else { return }
                MCPToolExecutionHandlerPhaseContext.setTestSink(nil)
                MainActor.assumeIsolated { change() }
            }
            defer { MCPToolExecutionHandlerPhaseContext.setTestSink(nil) }
            try await MCPToolExecutionHandlerPhaseContext.$recorder.withValue(.init(origin: .zero, now: { .zero })) {
                try await operation()
            }
        }

        /// The worktrees `reader` uses over the fixture's connection. Empty means the main checkout, and nil
        /// that the call was refused. A refused Oracle send throws `refusal`, and the other readers answer a refusal
        /// with a closed lookup.
        @MainActor
        private func worktrees(
            readBy reader: StoredCheckoutReader,
            in fixture: Fixture,
            refusedAs refusal: MCPServerViewModel.FileToolAuthorityFailure = .superseded
        ) async throws -> [String]? {
            let server = fixture.window.mcpServer
            var lookup: WorkspaceLookupContext?
            switch reader {
            case .oracle:
                server.setOracleChatSendOverrideForTesting { _, _, context, _ in
                    lookup = context?.packaging.lookupContext
                    return ["chat_id": .string("stored-checkout"), "response": .string("ok")]
                }
                defer { server.setOracleChatSendOverrideForTesting(nil) }
                do {
                    _ = try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                        try await server.executeOracleSendForTesting(args: [
                            "message": .string("Which checkout?"),
                            "mode": .string("chat"),
                            "new_chat": .bool(true)
                        ])
                    }
                } catch {
                    XCTAssertEqual(error as? MCPServerViewModel.FileToolAuthorityFailure, refusal, "\(error)")
                    return nil
                }
                let sent = try XCTUnwrap(lookup, "The Oracle send had no lookup")
                XCTAssertNotEqual(sent, AgentWorkspaceLookupContextResolver.failClosedLookupContext)
            case .selectionReply:
                let context = try server.resolveTabContextSnapshot(from: metadata(for: fixture), toolName: "selection")
                lookup = await server.lookupContext(for: context.snapshot)
            case .selectionTool:
                lookup = await server.resolveFileToolLookupContext(from: metadata(for: fixture))
            }
            guard let lookup, lookup != AgentWorkspaceLookupContextResolver.failClosedLookupContext else { return nil }
            return lookup.bindingProjection?.physicalRootRefs.map(\.standardizedFullPath) ?? []
        }

        @MainActor
        private func bindContext(
            _ contextID: UUID,
            over connection: ProductionMCPConnection
        ) async throws -> BindContextResponse {
            let result = try await connection.client.callTool(name: "bind_context", arguments: [
                "op": .string("bind"),
                "context_id": .string(contextID.uuidString),
                "_rawJSON": .bool(true)
            ])
            XCTAssertNotEqual(result.isError, true, toolText(result))
            let data = try XCTUnwrap(toolText(result).data(using: .utf8))
            return try JSONDecoder().decode(BindContextResponse.self, from: data)
        }

        /// Reads `path` through the connection's binding, or through `contextID` as a one-shot hint.
        @MainActor
        private func readFile(
            _ path: String,
            contextID: UUID? = nil,
            over connection: ProductionMCPConnection
        ) async throws -> ToolResultDTOs.ReadFileReply {
            var arguments: [String: Value] = ["path": .string(path), "_rawJSON": .bool(true)]
            if let contextID {
                arguments["context_id"] = .string(contextID.uuidString)
            }
            let result = try await connection.client.callTool(name: MCPWindowToolName.readFile, arguments: arguments)
            let data = try XCTUnwrap(toolText(result).data(using: .utf8))
            return try JSONDecoder().decode(ToolResultDTOs.ReadFileReply.self, from: data)
        }

        private func worktreeBinding(logicalRoot: URL, worktreeRoot: URL) -> AgentSessionWorktreeBinding {
            AgentSessionWorktreeBinding(
                id: "bind-authority-binding",
                repositoryID: "bind-authority-repo",
                repoKey: logicalRoot.path,
                logicalRootPath: logicalRoot.path,
                logicalRootName: "bind-authority-root",
                worktreeID: "bind-authority-worktree",
                worktreeRootPath: worktreeRoot.path,
                worktreeName: "stale-worktree",
                branch: "bugfix/stale-worktree",
                source: "test"
            )
        }

        /// Reports the tab's agent session as already hydrated with `bindings`.
        @MainActor
        private func installHydratedWorktreeBindings(
            _ bindings: [AgentSessionWorktreeBinding],
            on server: MCPServerViewModel
        ) {
            let previousProvider = server.agentWorktreeBindingStateProvider
            let previousResolver = server.agentWorktreeBindingStateResolver
            server.agentWorktreeBindingStateProvider = { _, _ in .hydrated(bindings) }
            server.agentWorktreeBindingStateResolver = { _, _ in .hydrated(bindings) }
            addTeardownBlock { @MainActor in
                server.agentWorktreeBindingStateProvider = previousProvider
                server.agentWorktreeBindingStateResolver = previousResolver
            }
        }

        /// Reports the tab's agent-session worktree binding as unhydrated until the resolver runs,
        /// and runs `duringHydration` inside that await, the window in which a route can be replaced.
        /// Setting the returned state to unhydrated unloads the session again.
        @MainActor
        @discardableResult
        private func installWorktreeBindingHydration(
            on server: MCPServerViewModel,
            duringHydration: @escaping @MainActor () async -> Void = {}
        ) -> WorktreeBindingStateBox {
            let state = WorktreeBindingStateBox()
            let previousProvider = server.agentWorktreeBindingStateProvider
            let previousResolver = server.agentWorktreeBindingStateResolver
            server.agentWorktreeBindingStateProvider = { _, _ in state.value }
            server.agentWorktreeBindingStateResolver = { _, _ in
                await duringHydration()
                state.value = .hydrated([])
                return state.value
            }
            addTeardownBlock { @MainActor in
                server.agentWorktreeBindingStateProvider = previousProvider
                server.agentWorktreeBindingStateResolver = previousResolver
            }
            return state
        }

        @MainActor
        private func installRootCatalogCaptureHook(
            on fixture: Fixture,
            _ action: @escaping @MainActor () -> Void
        ) {
            let manager = fixture.window.workspaceManager
            manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting { action() }
            addTeardownBlock { @MainActor in
                manager.setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(nil)
            }
        }

        @MainActor
        private static func reassignAgentSession(of fixture: Fixture) {
            let manager = fixture.window.workspaceManager
            guard let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == fixture.workspace.id }),
                  let tabIndex = manager.workspaces[workspaceIndex].composeTabs
                      .firstIndex(where: { $0.id == fixture.contextID })
            else { return XCTFail("Hinted tab must exist before it is reassigned") }
            manager.workspaces[workspaceIndex].composeTabs[tabIndex].activeAgentSessionID = UUID()
        }

        @MainActor
        private func assertSuperseded(
            _ label: String = "",
            _ operation: @MainActor () async throws -> Void,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            await assertRefused(as: .superseded, operation, file: file, line: line, label: label)
        }

        @MainActor
        private func assertScopeUnavailable(
            _ operation: @MainActor () async throws -> Void,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            await assertRefused(as: .worktreeScopeUnavailable, operation, file: file, line: line)
        }

        @MainActor
        private func assertRefused(
            as expected: MCPServerViewModel.FileToolAuthorityFailure,
            _ operation: @MainActor () async throws -> Void,
            file: StaticString,
            line: UInt,
            label: String = ""
        ) async {
            do {
                try await operation()
                XCTFail("Expected \(expected) \(label)", file: file, line: line)
            } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                XCTAssertEqual(failure, expected, label, file: file, line: line)
            } catch {
                XCTFail("Unexpected error: \(error) \(label)", file: file, line: line)
            }
        }

        @MainActor
        private func makeFixture(
            rootPaths: [String],
            activeAgentSessionID: UUID? = nil,
            worktreeScope: ComposeTabWorktreeScope? = nil,
            additionalTabIDs: [UUID] = []
        ) async throws -> Fixture {
            let contextID = UUID()
            return try await makeFixture(
                workspace: WorkspaceModel(
                    name: "Authority",
                    repoPaths: rootPaths,
                    composeTabs: [ComposeTabState(
                        id: contextID,
                        name: "Context",
                        activeAgentSessionID: activeAgentSessionID,
                        worktreeScope: worktreeScope
                    )] + additionalTabIDs.map { ComposeTabState(id: $0, name: "Other") },
                    activeComposeTabID: contextID
                ),
                contextID: contextID
            )
        }

        /// A connection bound to its tab without stored file access, and a second workspace that its window can show.
        @MainActor
        private func makeBoundFixtureWithOtherWorkspace(
            activeAgentSessionID: UUID? = nil
        ) async throws -> (fixture: Fixture, other: WorkspaceModel) {
            let fixture = try await makeFixture(
                rootPaths: [makeTemporaryRoot().path], activeAgentSessionID: activeAgentSessionID
            )
            let other = try WorkspaceModel(
                name: "Other", repoPaths: [makeTemporaryRoot().path], composeTabs: [ComposeTabState(name: "Other")]
            )
            fixture.window.workspaceManager.workspaces.append(other)
            try bind(fixture.contextID, in: fixture)
            return (fixture, other)
        }

        /// Opens `workspace` in a new window, which has its own store and no projections.
        @MainActor
        private func makeFixture(workspace: WorkspaceModel, contextID: UUID) async throws -> Fixture {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
            let window = WindowState()
            addTeardownBlock { @MainActor in await window.workspaceFilesViewModel.stopFileWatchers() }
            await window.workspaceManager.awaitInitialized()
            window.workspaceManager.workspaces = [workspace]
            let result = await window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "bind-context-file-authority-test"
            )
            XCTAssertTrue(result.didSwitch)
            return Fixture(
                window: window,
                workspace: workspace,
                contextID: contextID,
                connectionID: UUID()
            )
        }

        private func makeTemporaryRoot() throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("repoprompt-bind-authority-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            return root
        }

        @MainActor
        private func metadata(for fixture: Fixture) -> MCPServerViewModel.RequestMetadata {
            MCPServerViewModel.RequestMetadata(
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                windowID: fixture.window.windowID
            )
        }

        /// A call that names only the fixture's window, made while its connection was bound to `tabID`.
        @MainActor
        private func windowMetadata(
            for fixture: Fixture, boundTo tabID: UUID, byRun: Bool = false
        ) -> MCPServerViewModel.RequestMetadata {
            let window = fixture.window
            return MCPServerViewModel.RequestMetadata(
                connectionID: fixture.connectionID, clientName: nil, windowID: window.windowID,
                explicitWindowRoutingHint: .init(
                    connectionID: fixture.connectionID, toolName: MCPWindowToolName.agentRun, windowID: window.windowID,
                    windowStateIdentity: ObjectIdentifier(window),
                    serverViewModelIdentity: ObjectIdentifier(window.mcpServer),
                    provenance: .hiddenWindowArgument, boundTab: .init(id: tabID, belongsToRun: byRun)
                )
            )
        }

        @MainActor
        private func bind(_ tabID: UUID, in fixture: Fixture) throws {
            try fixture.window.mcpServer.bindTabForConnection(
                connectionID: fixture.connectionID, clientName: nil, tabID: tabID,
                workspaceID: fixture.workspace.id, windowID: fixture.window.windowID
            )
        }

        /// Binds the fixture's connection while one of its calls is running, and returns the new binding's generation.
        @MainActor
        private func replaceBinding(with tabID: UUID, in fixture: Fixture) -> UInt64? {
            XCTAssertNoThrow(try bind(tabID, in: fixture))
            return fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID]?.readFileAutoSelectionGeneration
        }

        @MainActor
        private func assertBinding(
            in fixture: Fixture, isStill tabID: UUID, generation: UInt64?, _ label: String, line: UInt = #line
        ) throws {
            let bound = try XCTUnwrap(fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID], label, line: line)
            XCTAssertEqual(bound.tabID, tabID, label, line: line)
            XCTAssertEqual(bound.readFileAutoSelectionGeneration, try XCTUnwrap(generation, label, line: line), label, line: line)
        }

        @MainActor
        private func hintMetadata(for fixture: Fixture) -> MCPServerViewModel.RequestMetadata {
            MCPServerViewModel.RequestMetadata(
                connectionID: fixture.connectionID,
                clientName: "BindContextFileAuthorityTests",
                windowID: fixture.window.windowID,
                tabContextHint: MCPServerViewModel.TabContextHint(
                    tabID: fixture.contextID,
                    workspaceID: fixture.workspace.id,
                    windowID: fixture.window.windowID
                )
            )
        }

        private func toolText(_ result: (content: [MCP.Tool.Content], isError: Bool?)) -> String {
            result.content.compactMap { content -> String? in
                if case let .text(text, _, _) = content {
                    return text
                }
                return nil
            }.joined(separator: "\n")
        }

        private func makeProductionMCPConnection() async throws -> ProductionMCPConnection {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENFILE)
            }
            defer {
                for descriptor in descriptors where descriptor >= 0 {
                    Darwin.close(descriptor)
                }
            }

            let connectionID = UUID()
            let sessionToken = "bind-file-authority-\(UUID().uuidString)"
            let clientName = "BindContextFileAuthorityTests"
            let networkManager = ServerNetworkManager.shared
            let wasNetworkManagerRunning = await networkManager.isRunning()
            let connectionManager = try BootstrapSocketConnectionManager(
                connectionID: connectionID,
                sessionToken: sessionToken,
                clientPid: Int(getpid()),
                observedKernelPeerPID: Int(getpid()),
                clientName: clientName,
                purpose: .unknown,
                codeMapsDisabled: true,
                connectedFD: descriptors[0],
                parentManager: networkManager
            )
            descriptors[0] = -1
            let clientTransport = try UnixSocketMCPTransport(
                connectedFD: descriptors[1],
                connectionID: connectionID,
                correlationConnectionID: sessionToken
            )
            descriptors[1] = -1
            await networkManager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: connectionManager,
                pendingClientID: clientName
            )
            _ = await networkManager.debugInstallConnectionLimiterForTesting(connectionID: connectionID)

            do {
                try await connectionManager.start { $0.name == clientName }
                let client = Client(name: clientName, version: "1.0")
                _ = try await client.connect(transport: clientTransport)
                return ProductionMCPConnection(
                    client: client,
                    connectionID: connectionID,
                    connectionManager: connectionManager,
                    wasNetworkManagerRunning: wasNetworkManagerRunning
                )
            } catch {
                await clientTransport.disconnect()
                await connectionManager.stop()
                await networkManager.debugRemoveConnection(connectionID)
                if !wasNetworkManagerRunning {
                    await networkManager.stop()
                }
                throw error
            }
        }
    }

    private struct Fixture {
        let window: WindowState
        let workspace: WorkspaceModel
        let contextID: UUID
        let connectionID: UUID
    }

    private enum StoredCheckoutReader: CaseIterable {
        case oracle, selectionReply, selectionTool
    }

    /// What a read over the binding gets once its window shows the bound workspace again.
    private enum AnswerAfterReturn {
        case refused, works, refusedOrWorks
    }

    private enum AffinityFailure: Error {
        case injected
    }

    @MainActor
    private final class WorktreeBindingStateBox {
        var value: AgentSessionWorktreeBindingState = .unhydrated
    }

    private actor RootHydrationSuspensionGate {
        private var held = false
        private var released = false
        private var heldWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            held = true
            let waiters = heldWaiters
            heldWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !released else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func waitUntilHeld() async {
            guard !held else { return }
            await withCheckedContinuation { heldWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private struct ProductionMCPConnection {
        let client: Client
        let connectionID: UUID
        let connectionManager: BootstrapSocketConnectionManager
        let wasNetworkManagerRunning: Bool

        func cleanup() async {
            let networkManager = ServerNetworkManager.shared
            await client.disconnect()
            await connectionManager.stop()
            await networkManager.debugRemoveConnection(connectionID)
            if !wasNetworkManagerRunning {
                await networkManager.stop()
            }
        }
    }
#endif
