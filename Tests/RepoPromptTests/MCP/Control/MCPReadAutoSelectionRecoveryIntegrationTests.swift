import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptShared
import XCTest

#if DEBUG
    @MainActor
    final class MCPReadAutoSelectionRecoveryIntegrationTests: XCTestCase {
        func testBackgroundReadSelectionDoesNotBlockLaterDrainsOrChangeForegroundSelection() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = context.window.workspaceManager
                var endpoint: PersistentMCPTestEndpoint?
                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(label: "background-reader", fixture: fixture)
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    let created = await context.window.promptManager.createBackgroundComposeTab(strategy: .blank, name: "Foreground")
                    let foreground = try XCTUnwrap(created)
                    await context.window.promptManager.switchComposeTab(foreground.id)
                    let foregroundSelection = Set(context.window.workspaceFilesViewModel.selectedFiles.map(\.fullPath))
                    XCTAssertFalse(foregroundSelection.contains(context.fileURL.path))

                    let read = try await caller.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": context.fileURL.path]
                    )
                    XCTAssertFalse(read.rawJSON.contains("\"isError\":true"), read.rawJSON)
                    let metadata = MCPServerViewModel.RequestMetadata(
                        connectionID: caller.connectionID, clientName: nil, windowID: context.window.windowID
                    )
                    let firstDrain = try await server.drainReadFileAutoSelection(
                        metadata: metadata,
                        requirement: .mirroredSelectionAndMetrics
                    )
                    XCTAssertEqual(firstDrain, .completed)
                    XCTAssertTrue(try XCTUnwrap(Self.storedSelection(context)).selectedPaths.contains(context.fileURL.path))
                    let add = try await caller.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "add", "paths": [context.fileURL.path]]
                    )
                    XCTAssertFalse(add.rawJSON.contains("\"isError\":true"), add.rawJSON)
                    XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, foreground.id)
                    XCTAssertEqual(Set(context.window.workspaceFilesViewModel.selectedFiles.map(\.fullPath)), foregroundSelection)

                    await context.window.promptManager.switchComposeTab(context.tabID)
                    XCTAssertTrue(context.window.workspaceFilesViewModel.selectedFiles.contains { $0.fullPath == context.fileURL.path })
                    await Self.cleanupEndpoint(caller, manager: fixture.networkManager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: fixture.networkManager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A read that times out while its automatic selection waits to apply doesn't add its file to the
        /// selection afterwards, and the next read of the file still does.
        func testTimedOutReadDoesNotAddItsFileToSelectionLater() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                var endpoint: PersistentMCPTestEndpoint?
                var read: Task<PersistentMCPTestRPCResponse, Error>?
                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(label: "timed-out-reader", fixture: fixture)
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                        await gate.enterAndWait()
                    }

                    // The read waits for its selection to apply, so the deadline lands while its intent is queued.
                    let activeRead = Task {
                        try await caller.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": context.fileURL.path, "_rawJSON": true]
                        )
                    }
                    read = activeRead
                    try await gate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    let timedOut = try await activeRead.value
                    read = nil
                    XCTAssertTrue(timedOut.rawJSON.contains("tool_execution_timeout"), timedOut.rawJSON)

                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await gate.release()
                    let metadata = MCPServerViewModel.RequestMetadata(
                        connectionID: caller.connectionID, clientName: nil, windowID: context.window.windowID
                    )
                    let drained = try await server.drainReadFileAutoSelection(
                        metadata: metadata,
                        requirement: .canonicalSelection
                    )
                    XCTAssertEqual(drained, .completed)
                    XCTAssertFalse(try XCTUnwrap(Self.storedSelection(context)).selectedPaths.contains(context.fileURL.path))

                    let reread = try await caller.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": context.fileURL.path]
                    )
                    XCTAssertFalse(reread.rawJSON.contains("\"isError\":true"), reread.rawJSON)
                    XCTAssertTrue(try XCTUnwrap(Self.storedSelection(context)).selectedPaths.contains(context.fileURL.path))

                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await Self.cleanupEndpoint(caller, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    read?.cancel()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await gate.release()
                    if let read {
                        _ = try? await read.value
                    }
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A read that times out while its selection is stuck keeps its lease until the selection ends, so it
        /// blocks the window like a stuck provider. Once the recovery horizon releases it, a read routed to the
        /// same tab by a window hint, which selects nothing, returns while the first read's selection is still
        /// stuck.
        func testATimedOutReadWithAStuckSelectionStopsHoldingUpItsTab() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let windowID = context.window.windowID
                let server = context.window.mcpServer
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let gate = MCPExecutionIgnoringCancellationGate()
                var endpoint: PersistentMCPTestEndpoint?
                var hintedRead: Task<PersistentMCPTestRPCResponse, Error>?

                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(label: "stuck-selection-reader", fixture: fixture)
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                        await gate.enterAndWait()
                    }

                    let stuckRead = Task {
                        try await caller.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": context.fileURL.path, "_rawJSON": true]
                        )
                    }
                    try await gate.waitUntilEntered(count: 1)
                    try await clock.waitForSleeperCount(1)
                    try await clock.advanceNext(expected: MCPTimeoutPolicy.boundedToolExecutionDeadline)
                    let timedOut = try await stuckRead.value
                    XCTAssertTrue(timedOut.rawJSON.contains("tool_execution_timeout"), timedOut.rawJSON)
                    let kept = await manager.debugCodeStructureSettlementDiagnostics(windowID: windowID)
                    XCTAssertEqual(kept.leases.map(\.state), ["awaiting_effects"])
                    XCTAssertEqual(kept.blockingCount, 1)

                    try await clock.advanceWithoutWakingSleepers(by: MCPCodeStructureSettlementRegistry.recoveryHorizon)
                    let toolsEnabled = await server.setWindowToolsEnabled(true)
                    XCTAssertTrue(toolsEnabled)
                    let hinted = try fixture.endpointA()
                    let hintedReturned = expectation(description: "the hinted read on the same tab returned")
                    hintedRead = Task {
                        defer { hintedReturned.fulfill() }
                        return try await hinted.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": context.fileURL.path, "_windowID": windowID]
                        )
                    }
                    await fulfillment(of: [hintedReturned], timeout: 10)
                    let hintedResponse = try await XCTUnwrap(hintedRead).value
                    hintedRead = nil
                    XCTAssertFalse(hintedResponse.rawJSON.contains("\"isError\":true"), hintedResponse.rawJSON)

                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await gate.release()
                    await manager.debugAwaitCodeStructureSettlementDrain(windowID: windowID)
                    XCTAssertFalse(try XCTUnwrap(Self.storedSelection(context)).selectedPaths.contains(context.fileURL.path))

                    _ = await server.setWindowToolsEnabled(false)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await Self.cleanupEndpoint(caller, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await gate.release()
                    hintedRead?.cancel()
                    if let hintedRead {
                        _ = try? await hintedRead.value
                    }
                    _ = await server.setWindowToolsEnabled(false)
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A read whose selection apply is stuck stays counted until that apply ends, even after the connection's
        /// next read passes the apply over. Stuck applies fill the window's recovery limit until the next call is
        /// refused, and ending held applies refunds the capacity they used.
        func testPassedOverSelectionAppliesStayCountedUntilTheyEnd() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let windowID = context.window.windowID
                let server = context.window.mcpServer
                let manager = fixture.networkManager
                let clock = MCPExportWatchdogManualClock()
                let deadline = MCPTimeoutPolicy.boundedToolExecutionDeadline
                // Six reads' applies stick. The seventh runs.
                let holds = SelectionApplyHolds(heldCount: 6)
                var endpoint: PersistentMCPTestEndpoint?

                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(label: "stuck-apply-reader", fixture: fixture)
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    await manager.debugSetToolExecutionWatchdogEnvironment(clock.environment)
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                        await holds.enter()
                    }

                    func read() async throws -> PersistentMCPTestRPCResponse {
                        try await caller.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": context.fileURL.path, "_rawJSON": true]
                        )
                    }
                    // The read's apply sticks at hold `index`, and the read times out at its deadline.
                    func stuckRead(_ index: Int) async throws {
                        let pending = Task { try await read() }
                        do {
                            try await holds.waitUntilEntered(count: index)
                        } catch {
                            let reply = try await pending.value
                            XCTFail("read \(index) never reached its selection apply (\(error)): \(reply.rawJSON)")
                            throw error
                        }
                        try await clock.waitForSleeper(expected: deadline)
                        try await clock.advanceSleeper(expected: deadline)
                        let reply = try await pending.value
                        XCTAssertTrue(reply.rawJSON.contains("tool_execution_timeout"), "read \(index): \(reply.rawJSON)")
                    }
                    func diagnostics() async -> MCPCodeStructureSettlementRegistry.Diagnostics {
                        await manager.debugCodeStructureSettlementDiagnostics(windowID: windowID)
                    }

                    // Each read passes over the previous read's stuck apply. A released stuck read and a newer one cap
                    // the window, and the read after them recovers it, quarantining both.
                    try await stuckRead(1)
                    try await clock.advanceWithoutWakingSleepers(by: MCPCodeStructureSettlementRegistry.recoveryHorizon)
                    try await stuckRead(2)
                    let afterFirstPassOver = await diagnostics()
                    XCTAssertEqual(afterFirstPassOver.leases.count, 2, "the passed-over read stopped counting while its apply was stuck")
                    try await stuckRead(3)
                    try await clock.advanceWithoutWakingSleepers(by: MCPCodeStructureSettlementRegistry.recoveryHorizon)
                    try await stuckRead(4)
                    try await stuckRead(5)
                    try await clock.advanceWithoutWakingSleepers(by: MCPCodeStructureSettlementRegistry.recoveryHorizon)
                    try await stuckRead(6)

                    let atLimit = await diagnostics()
                    XCTAssertEqual(atLimit.leases.map(\.state), Array(repeating: "awaiting_effects", count: 6))
                    XCTAssertEqual(atLimit.leases.count(where: { $0.recoveryID != nil }), 4)
                    XCTAssertEqual(
                        atLimit.quarantine.windowOutstandingRecoveryCount,
                        MCPCodeStructureSettlementRegistry.outstandingRecoveryLimitPerWindow
                    )
                    let refused = try await read()
                    XCTAssertTrue(refused.rawJSON.contains("quarantine_exhausted"), refused.rawJSON)
                    let appliesAfterRefusal = await holds.enteredCount()
                    XCTAssertEqual(appliesAfterRefusal, 6)

                    // Ending the first recovery's two stuck applies refunds that recovery. The next read then recovers
                    // the window and returns.
                    await holds.release(1)
                    await holds.release(2)
                    let refunded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                        await diagnostics().quarantine.windowOutstandingRecoveryCount == 1
                    }
                    XCTAssertTrue(refunded, "ending the held applies didn't refund their recovery")
                    let recovered = try await read()
                    XCTAssertFalse(recovered.rawJSON.contains("\"isError\":true"), recovered.rawJSON)

                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await holds.releaseAll()
                    // Bounded, so stuck applies that never give up their leases fail the test instead of hanging it.
                    let drained = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                        await diagnostics().leases.isEmpty
                    }
                    XCTAssertTrue(drained, "leases remained after every held apply ended")
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    await Self.cleanupEndpoint(caller, manager: manager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    await holds.releaseAll()
                    await manager.debugResetToolExecutionWatchdogEnvironment()
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        /// A read revoked after the selection worker checked its batch, while the write is about to land, is
        /// left out of the stored selection, and the read it shares the batch with still applies.
        func testReadRevokedJustBeforeTheSelectionWriteIsLeftOutWhileTheRestOfItsBatchApplies() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let coordinator = server.readFileAutoSelectionCoordinator
                let gate = MCPExecutionIgnoringCancellationGate()
                let liveRelativePath = "Sources/RevocationSurvivor.swift"
                let liveURL = context.rootURL.appendingPathComponent(liveRelativePath)
                var endpoint: PersistentMCPTestEndpoint?

                _ = try await context.window.workspaceFileContextStore.createFile(
                    rootID: context.rootID,
                    relativePath: liveRelativePath,
                    content: SwiftFixtureSource.emptyStruct("RevocationSurvivor")
                )
                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(label: "revoked-at-write", fixture: fixture)
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    let binding = try XCTUnwrap(server.tabContextByConnectionID[caller.connectionID])
                    let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
                        windowID: binding.windowID,
                        workspaceID: binding.workspaceID,
                        tabID: binding.tabID,
                        route: .bound(connectionID: caller.connectionID, runID: binding.runID),
                        bindingGeneration: binding.readFileAutoSelectionGeneration
                    )
                    let workspaceID = try XCTUnwrap(binding.workspaceID)
                    // The apply resolves its own lookup context; a batch's authority only has to match its batch.
                    let authority = MCPServerViewModel.FrozenFileToolAuthority(
                        lookupContext: .visibleWorkspace,
                        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot(
                            ticket: WorkspaceSearchReadinessTicket(workspaceID: workspaceID, generation: 1),
                            workspaceID: workspaceID,
                            configuredRootPaths: [],
                            primaryRoots: []
                        ),
                        sessionRootLifetimeSnapshot: nil,
                        sourceIdentity: nil
                    )
                    let revokedRead = MCPDomainInvocationFence()
                    let liveRead = MCPDomainInvocationFence()
                    server.setReadFileAutoSelectionPersistenceGateForTesting {
                        await gate.enterAndWait()
                    }

                    // The worker can't start until this test suspends, so both intents share one batch.
                    XCTAssertTrue(coordinator.enqueue(
                        intent: .full(paths: [context.fileURL.path]),
                        authority: authority,
                        fence: revokedRead,
                        for: key
                    ))
                    XCTAssertTrue(coordinator.enqueue(
                        intent: .full(paths: [liveURL.path]),
                        authority: authority,
                        fence: liveRead,
                        for: key
                    ))
                    try await gate.waitUntilEntered(count: 1)
                    revokedRead.revoke(origin: .watchdogDeadline)
                    server.setReadFileAutoSelectionPersistenceGateForTesting(nil)
                    await gate.release()

                    let drained = await coordinator.drain(.canonicalSelection, for: key)
                    XCTAssertEqual(drained, .completed)
                    let stored = try XCTUnwrap(Self.storedSelection(context))
                    XCTAssertFalse(stored.selectedPaths.contains(context.fileURL.path), "\(stored.selectedPaths)")
                    XCTAssertTrue(stored.selectedPaths.contains(liveURL.path), "\(stored.selectedPaths)")

                    await Self.cleanupEndpoint(caller, manager: fixture.networkManager)
                    endpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    server.setReadFileAutoSelectionPersistenceGateForTesting(nil)
                    await gate.release()
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: fixture.networkManager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testParkedMirrorConnectionRemovalPreservesSameWindowOwnerAndSelectionMutations() async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let manager = fixture.networkManager
                let server = fixture.contextA.window.mcpServer
                let mirrorGate = MCPExecutionIgnoringCancellationGate()
                let secondRelativePath = "Sources/RecoverySurvivor.swift"
                let secondURL = fixture.contextA.rootURL.appendingPathComponent(secondRelativePath)
                var removedEndpoint: PersistentMCPTestEndpoint?
                var survivorEndpoint: PersistentMCPTestEndpoint?
                var firstReadTask: Task<PersistentMCPTestRPCResponse, Error>?

                _ = try await fixture.contextA.window.workspaceFileContextStore.createFile(
                    rootID: fixture.contextA.rootID,
                    relativePath: secondRelativePath,
                    content: SwiftFixtureSource.emptyStruct("RecoverySurvivor")
                )
                do {
                    try await fixture.registerDomainWorkspace(fixture.contextA)
                    try await Self.activateWorkspace(fixture.contextA)
                    let first = try await Self.makeBoundEndpoint(
                        label: "parked-owner",
                        fixture: fixture
                    )
                    removedEndpoint = first
                    let survivor = try await Self.makeBoundEndpoint(
                        label: "surviving-owner",
                        fixture: fixture
                    )
                    survivorEndpoint = survivor

                    _ = try await survivor.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "clear"]
                    )
                    server.setReadFileAutoSelectionMirrorGateForTesting {
                        await mirrorGate.enterAndWait()
                    }
                    let activeFirstReadTask = Task {
                        try await first.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": fixture.contextA.fileURL.path]
                        )
                    }
                    firstReadTask = activeFirstReadTask
                    try await mirrorGate.waitUntilEntered(count: 1)

                    let removalTask = Task {
                        await manager.removeConnection(first.connectionID)
                    }
                    await mirrorGate.release()
                    await removalTask.value
                    _ = try? await activeFirstReadTask.value
                    firstReadTask = nil
                    removedEndpoint = nil
                    XCTAssertNil(server.tabContextByConnectionID[first.connectionID])
                    XCTAssertEqual(
                        server.tabContextByConnectionID[survivor.connectionID]?.tabID,
                        fixture.contextA.tabID
                    )

                    server.setReadFileAutoSelectionMirrorGateForTesting(nil)
                    let add = try await survivor.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: [
                            "op": "add",
                            "paths": [secondURL.path],
                            "view": "files"
                        ]
                    )
                    XCTAssertFalse(add.rawJSON.contains("\"isError\":true"), add.rawJSON)
                    let get = try await survivor.callTool(
                        name: MCPWindowToolName.manageSelection,
                        arguments: ["op": "get", "view": "files"]
                    )
                    let text = try Self.toolResultText(get)
                    XCTAssertTrue(text.contains(fixture.contextA.fileURL.lastPathComponent), text)
                    XCTAssertTrue(text.contains(secondURL.lastPathComponent), text)
                    XCTAssertEqual(
                        Set(server.tabContextByConnectionID[survivor.connectionID]?.selection.selectedPaths ?? []),
                        Set([fixture.contextA.fileURL.path, secondURL.path])
                    )

                    await Self.cleanupEndpoint(survivor, manager: manager)
                    survivorEndpoint = nil
                    await fixture.cleanup()
                    try await fixture.assertCleanedUp()
                } catch {
                    firstReadTask?.cancel()
                    await mirrorGate.release()
                    server.setReadFileAutoSelectionMirrorGateForTesting(nil)
                    if let firstReadTask {
                        _ = try? await firstReadTask.value
                    }
                    if let removedEndpoint {
                        await Self.cleanupEndpoint(removedEndpoint, manager: manager)
                    }
                    if let survivorEndpoint {
                        await Self.cleanupEndpoint(survivorEndpoint, manager: manager)
                    }
                    await fixture.cleanup()
                    throw error
                }
            }
        }

        func testDeferredSelectionPrerequisiteIsReportedAsItsOwnErrorNotCancellation() async throws {
            // A zero mirror wait defers every drain while the read's mirror is held.
            try await withHeldMirrorRead(label: "deferred", mirrorWaitTimeout: .zero) { held in
                // A repeated call gets the same refusal, not a busy tab, because the first released its admission.
                for attempt in 1 ... 2 {
                    let text = try await held.refusalText(
                        MCPWindowToolName.contextBuilder,
                        ["instructions": "selection prerequisite regression", "response_type": "clarify"],
                        code: "context_builder_selection_prerequisite_deferred"
                    )
                    XCTAssertFalse(text.contains(Self.contextBuilderBusyText), "attempt \(attempt): \(text)")
                }

                _ = try await held.refusalText(
                    MCPWindowToolName.manageSelection,
                    ["op": "add", "paths": [held.addedURL.path]],
                    code: "selection_prerequisite_deferred"
                )
                _ = try await held.refusalText(
                    MCPWindowToolName.workspaceContext,
                    ["include": ["selection"]],
                    code: "selection_prerequisite_deferred"
                )

                let operationID = "selection-prerequisite-export-\(UUID().uuidString)"
                let exportURL = held.context.rootURL.appendingPathComponent("\(operationID).md")
                _ = try await held.refusalText(
                    MCPWindowToolName.prompt,
                    ["op": "export", "path": exportURL.path, "operation_id": operationID],
                    code: "selection_prerequisite_deferred"
                )
                XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path), "A refused export wrote its file")
                let journal = try await AppDomainRuntimeComposition.shared.runtime.mutationJournal.snapshot()
                let records = journal.recordSnapshots.filter { $0.operationID == operationID }
                XCTAssertEqual(records.map(\.status), [.failedBeforeCommit])
            }
        }

        func testAskOracleReportsADeferredSelectionPrerequisiteInTheAgentsTab() async throws {
            try await withHeldMirrorRead(label: "deferred-oracle", mirrorWaitTimeout: .zero, agentModeRunID: UUID()) { held in
                let oracleSends = OracleSendCounter()
                held.server.setOracleChatSendOverrideForTesting { _, _, _, _ in
                    oracleSends.count += 1
                    return [:]
                }
                defer { held.server.setOracleChatSendOverrideForTesting(nil) }
                // The test calls the window tool directly because the fixture doesn't grant `ask_oracle` over the socket.
                let oracleError = try await held.inProcessCallError(
                    MCPWindowToolName.askOracle,
                    ["message": .string("selection prerequisite regression")]
                )
                let oracleText = oracleError?.localizedDescription ?? "ask_oracle completed"
                XCTAssertTrue(oracleText.hasPrefix("selection_prerequisite_deferred:"), oracleText)
                XCTAssertEqual(oracleSends.count, 0, "A refused ask_oracle sent an Oracle request")
                XCTAssertEqual(held.storedSelection, held.expectedSelection, "ask_oracle changed the selection")
            }
        }

        func testCanonicalSelectionPrerequisiteInvalidatedIsReportedAsItsOwnError() async throws {
            let rows: [(tool: String, arguments: [String: Any])] = [
                (MCPWindowToolName.manageSelection, ["op": "get"]),
                (MCPWindowToolName.getFileTree, ["mode": "selected"]),
                // Without paths, get_code_structure starts from the selection.
                (MCPWindowToolName.getCodeStructure, [:])
            ]
            // Each row removes the connection's binding, so each row gets its own fixture.
            for (tool, arguments) in rows {
                try await withHeldCanonicalRead(label: tool) { held, _ in
                    let waiting = held.probe.expect(.waiterRegistered, on: .canonical)
                    let endpoint = held.endpoint
                    let call = Task { @MainActor in
                        try await endpoint.callTool(name: tool, arguments: arguments)
                    }
                    _ = await Self.awaitEvent(waiting)
                    held.server.removeTabContext(
                        forConnectionID: endpoint.connectionID,
                        clientName: nil,
                        windowID: held.context.window.windowID
                    )
                    let text = try await Self.toolResultText(call.value)
                    XCTAssertTrue(text.hasPrefix("Error: selection_prerequisite_invalidated:"), "\(tool): \(text)")
                    XCTAssertEqual(held.storedSelection, held.expectedSelection, tool)
                }
            }
        }

        /// An Agent Mode read replies before the app has applied its selection. Clients are told to export after that
        /// reply, so the export has to wait for the apply and use the selection it leaves.
        func testAgentModeExportIncludesAReadWhoseSelectionTheAppIsStillApplying() async throws {
            for tool in [MCPWindowToolName.prompt, MCPWindowToolName.workspaceContext] {
                try await withHeldCanonicalRead(label: "export-\(tool)") { held, releaseApply in
                    let exportURL = held.context.rootURL.appendingPathComponent("agent-mode-export.md")
                    let waiting = held.probe.expect(.waiterRegistered, on: .canonical)
                    let endpoint = held.endpoint
                    let call = Task { @MainActor in
                        try await endpoint.callTool(
                            name: tool,
                            arguments: ["op": "export", "path": exportURL.path, "copy_preset": "plan"],
                            timeoutSeconds: 30
                        )
                    }
                    // This records a failure instead of throwing, so an export that doesn't wait still ends before cleanup.
                    _ = await Self.awaitEvent(waiting)
                    await releaseApply()
                    let reply = try await call.value
                    XCTAssertFalse(reply.rawJSON.contains("\"isError\":true"), "\(tool): \(reply.rawJSON)")
                    let content = try String(contentsOf: exportURL, encoding: .utf8)
                    XCTAssertTrue(content.contains(held.context.sentinel), "\(tool): \(content)")
                }
            }
        }

        func testSelectionPrerequisiteWaitCancelledByCallerStaysCancellation() async throws {
            enum Row: CaseIterable {
                case contextBuilder, manageSelection
            }

            for row in Row.allCases {
                try await withHeldMirrorRead(label: "cancelled-\(row)", mirrorWaitTimeout: .seconds(60)) { held in
                    let error: Error? = switch row {
                    case .contextBuilder:
                        try await held.cancelWhileWaiting(MCPWindowToolName.contextBuilder, [
                            "instructions": .string("selection prerequisite regression"),
                            "response_type": .string("clarify")
                        ])
                    case .manageSelection:
                        try await held.cancelWhileWaiting(MCPWindowToolName.manageSelection, [
                            "op": .string("add"),
                            "paths": .array([.string(held.addedURL.path)])
                        ])
                    }
                    XCTAssertTrue(error is MCPToolExecutionCancelledError, "\(row): \(String(describing: error))")
                    XCTAssertEqual(held.coordinator.debugSnapshot().mirrorWaiterCount, 0, "\(row)")
                    XCTAssertEqual(held.storedSelection, held.expectedSelection, "\(row)")
                    if row == .contextBuilder {
                        // The cancelled call released its admission, so the next call isn't refused as busy.
                        held.coordinator.setMirrorWaitTimeoutForTesting(.zero)
                        let reply = try await held.endpoint.callTool(
                            name: MCPWindowToolName.contextBuilder,
                            arguments: ["instructions": "selection prerequisite regression", "response_type": "clarify"]
                        )
                        let text = try Self.toolResultText(reply)
                        XCTAssertFalse(text.contains(Self.contextBuilderBusyText), text)
                    }
                }
            }
        }

        private static let contextBuilderBusyText = "Context Builder is already running for this tab."
        private static let addedRelativePath = "Sources/PrerequisiteAddition.swift"

        /// A real bound read whose selection prerequisite can't complete while a test hook holds one of its lanes.
        @MainActor
        private struct HeldRead {
            let fixture: PersistentMCPTestFixture
            let endpoint: PersistentMCPTestEndpoint
            let probe: SelectionLaneProbe
            /// The stored selection a refused or cancelled tool must leave in place.
            let expectedSelection: StoredSelection

            var context: PersistentMCPTestContext {
                fixture.contextA
            }

            var server: MCPServerViewModel {
                context.window.mcpServer
            }

            var coordinator: MCPReadFileAutoSelectionCoordinator {
                server.readFileAutoSelectionCoordinator
            }

            /// A file the read didn't select, for rows that add to the selection.
            var addedURL: URL {
                context.rootURL.appendingPathComponent(MCPReadAutoSelectionRecoveryIntegrationTests.addedRelativePath)
            }

            var storedSelection: StoredSelection? {
                MCPReadAutoSelectionRecoveryIntegrationTests.storedSelection(context)
            }

            /// Calls `tool` on the bound connection, checks that it was refused with `code` and
            /// changed no selection, and returns the reply text.
            func refusalText(
                _ tool: String,
                _ arguments: [String: Any],
                code: String,
                file: StaticString = #filePath,
                line: UInt = #line
            ) async throws -> String {
                let reply = try await endpoint.callTool(name: tool, arguments: arguments)
                let text = try MCPReadAutoSelectionRecoveryIntegrationTests.toolResultText(reply)
                XCTAssertTrue(reply.rawJSON.contains("\"isError\":true"), "\(tool): \(reply.rawJSON)", file: file, line: line)
                XCTAssertTrue(text.hasPrefix("Error: \(code):"), "\(tool): \(text)", file: file, line: line)
                XCTAssertFalse(
                    text.contains(MCPToolExecutionCancelledError().localizedDescription),
                    "\(tool): \(text)",
                    file: file,
                    line: line
                )
                XCTAssertEqual(storedSelection, expectedSelection, "\(tool) changed the selection", file: file, line: line)
                return text
            }

            /// Calls `toolName` in process for the bound connection and returns what it threw, or nil.
            /// `whileRunning` receives the call's task once it has started.
            func inProcessCallError(
                _ toolName: String,
                _ arguments: [String: Value],
                whileRunning: @MainActor (Task<Error?, Never>) async -> Void = { _ in }
            ) async throws -> Error? {
                let tools = await server.windowMCPTools
                let tool = try XCTUnwrap(tools.first { $0.name == toolName }, "\(toolName) is not a window tool")
                let connectionID = endpoint.connectionID
                server.setRequestMetadataOverrideForTesting(.init(
                    connectionID: connectionID,
                    clientName: nil,
                    windowID: context.window.windowID
                ))
                defer { server.setRequestMetadataOverrideForTesting(nil) }
                let invocation = Task { @MainActor () -> Error? in
                    do {
                        // context_builder finds the caller's binding through this task-local, as a socket call does.
                        _ = try await ServerNetworkManager.$currentConnectionID.withValue(connectionID) {
                            try await tool(arguments)
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
                await whileRunning(invocation)
                return await invocation.value
            }

            /// Calls `toolName` in process, cancels the caller once its drain waits on the held mirror,
            /// and returns what the call threw.
            func cancelWhileWaiting(_ toolName: String, _ arguments: [String: Value]) async throws -> Error? {
                let waiting = probe.expect(.waiterRegistered, on: .mirror)
                return try await inProcessCallError(toolName, arguments) { invocation in
                    _ = await MCPReadAutoSelectionRecoveryIntegrationTests.awaitEvent(waiting)
                    invocation.cancel()
                }
            }
        }

        /// Runs `body` while a bound read's physical mirror is held, so a mirrored drain waits at most
        /// `mirrorWaitTimeout` and then defers.
        private func withHeldMirrorRead(
            label: String,
            mirrorWaitTimeout: Duration,
            agentModeRunID: UUID? = nil,
            _ body: @MainActor (HeldRead) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let coordinator = server.readFileAutoSelectionCoordinator
                let probe = SelectionLaneProbe(context: context)
                let mirrorGate = MCPExecutionIgnoringCancellationGate()
                let mirrorEntered = XCTestExpectation(description: "the read's mirror reached its gate")
                mirrorEntered.assertForOverFulfill = false
                var endpoint: PersistentMCPTestEndpoint?
                var mirrorHeld = false
                @MainActor
                func releaseHeldRead() async {
                    coordinator.setMirrorWaitTimeoutForTesting(.seconds(10))
                    let mirrorStopped = probe.expect(.workerStopped, on: .mirror)
                    await mirrorGate.release()
                    if mirrorHeld {
                        _ = await Self.awaitEvent(mirrorStopped)
                    }
                    server.setReadFileAutoSelectionMirrorGateForTesting(nil)
                    MCPReadFileAutoSelectionDiagnosticTracer.setTestSink(nil)
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: fixture.networkManager)
                    }
                    endpoint = nil
                    await fixture.cleanup()
                }

                _ = try await context.window.workspaceFileContextStore.createFile(
                    rootID: context.rootID,
                    relativePath: Self.addedRelativePath,
                    content: SwiftFixtureSource.emptyStruct("PrerequisiteAddition")
                )
                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(
                        label: "prerequisite-\(label)",
                        fixture: fixture,
                        agentModeRunID: agentModeRunID
                    )
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    MCPReadFileAutoSelectionDiagnosticTracer.setTestSink { probe.record($0) }
                    server.setReadFileAutoSelectionMirrorGateForTesting {
                        mirrorEntered.fulfill()
                        await mirrorGate.enterAndWait()
                    }
                    // A CLI read waits for its own mirror before it replies; a zero wait lets it reply while the mirror is held.
                    coordinator.setMirrorWaitTimeoutForTesting(.zero)
                    let read = try await caller.callTool(
                        name: MCPWindowToolName.readFile,
                        arguments: ["path": context.fileURL.path]
                    )
                    XCTAssertFalse(read.rawJSON.contains("\"isError\":true"), read.rawJSON)
                    mirrorHeld = await Self.awaitEvent(mirrorEntered)
                    coordinator.setMirrorWaitTimeoutForTesting(mirrorWaitTimeout)
                    let accepted = try XCTUnwrap(Self.storedSelection(context))
                    XCTAssertTrue(accepted.selectedPaths.contains(context.fileURL.path))
                    try await body(HeldRead(
                        fixture: fixture,
                        endpoint: caller,
                        probe: probe,
                        expectedSelection: accepted
                    ))
                    await releaseHeldRead()
                    try await fixture.assertCleanedUp()
                } catch {
                    await releaseHeldRead()
                    throw error
                }
            }
        }

        /// Runs `body` while a bound Agent Mode read's canonical apply is held, so its selection hasn't
        /// landed and a canonical drain waits until the test resolves it. `body` can call its second argument to let the
        /// apply finish; otherwise cleanup does.
        private func withHeldCanonicalRead(
            label: String,
            _ body: @MainActor (HeldRead, @MainActor () async -> Void) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { lease in
                let fixture = try await PersistentMCPTestFixture.make(
                    lease: lease,
                    domainRuntime: AppDomainRuntimeComposition.shared.runtime
                )
                let context = fixture.contextA
                let server = context.window.mcpServer
                let probe = SelectionLaneProbe(context: context)
                let canonicalGate = MCPExecutionIgnoringCancellationGate()
                let canonicalEntered = XCTestExpectation(description: "the read's canonical apply reached its gate")
                canonicalEntered.assertForOverFulfill = false
                var endpoint: PersistentMCPTestEndpoint?
                var canonicalHeld = false
                @MainActor
                func releaseApply() async {
                    // The worker stops once, so only the release that ends a held apply waits for it.
                    guard canonicalHeld else { return await canonicalGate.release() }
                    canonicalHeld = false
                    let canonicalStopped = probe.expect(.workerStopped, on: .canonical)
                    await canonicalGate.release()
                    _ = await Self.awaitEvent(canonicalStopped)
                }
                @MainActor
                func releaseHeldRead() async {
                    await releaseApply()
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting(nil)
                    MCPReadFileAutoSelectionDiagnosticTracer.setTestSink(nil)
                    if let endpoint {
                        await Self.cleanupEndpoint(endpoint, manager: fixture.networkManager)
                    }
                    endpoint = nil
                    await fixture.cleanup()
                }

                do {
                    try await fixture.registerDomainWorkspace(context)
                    try await Self.activateWorkspace(context)
                    let caller = try await Self.makeBoundEndpoint(
                        label: "canonical-\(label)",
                        fixture: fixture,
                        agentModeRunID: UUID()
                    )
                    endpoint = caller
                    _ = try await caller.callTool(name: MCPWindowToolName.manageSelection, arguments: ["op": "clear"])
                    let before = try XCTUnwrap(Self.storedSelection(context))
                    MCPReadFileAutoSelectionDiagnosticTracer.setTestSink { probe.record($0) }
                    server.setReadFileAutoSelectionCanonicalApplyGateForTesting {
                        canonicalEntered.fulfill()
                        await canonicalGate.enterAndWait()
                    }
                    let read = Task { @MainActor in
                        try await caller.callTool(
                            name: MCPWindowToolName.readFile,
                            arguments: ["path": context.fileURL.path]
                        )
                    }
                    canonicalHeld = await Self.awaitEvent(canonicalEntered)
                    let readReply = try await read.value
                    XCTAssertFalse(readReply.rawJSON.contains("\"isError\":true"), readReply.rawJSON)
                    XCTAssertEqual(Self.storedSelection(context), before)
                    try await body(HeldRead(
                        fixture: fixture,
                        endpoint: caller,
                        probe: probe,
                        expectedSelection: before
                    ), releaseApply)
                    await releaseHeldRead()
                    try await fixture.assertCleanedUp()
                } catch {
                    await releaseHeldRead()
                    throw error
                }
            }
        }

        /// Waits up to 10 s for `expectation`, records a failure if it expires, and reports whether it was fulfilled.
        private static func awaitEvent(
            _ expectation: XCTestExpectation,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async -> Bool {
            let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 10)
            XCTAssertEqual(result, .completed, "Timed out waiting until \(expectation.description)", file: file, line: line)
            return result == .completed
        }

        /// Opens a socket client and binds it to `contextA`'s tab. With `agentModeRunID`, the
        /// connection is an Agent Mode run's, whose reads reply before their selection lands.
        static func makeBoundEndpoint(
            label: String,
            fixture: PersistentMCPTestFixture,
            agentModeRunID: UUID? = nil,
            additionalTools: Set<String> = []
        ) async throws -> PersistentMCPTestEndpoint {
            let manager = fixture.networkManager
            let context = fixture.contextA
            let clientName = "read-recovery-\(label)-\(UUID().uuidString)"
            if let agentModeRunID {
                await manager.installClientConnectionPolicy(
                    for: clientName,
                    windowID: context.window.windowID,
                    restrictedTools: [],
                    tabID: context.tabID,
                    runID: agentModeRunID,
                    additionalTools: additionalTools,
                    purpose: .agentModeRun
                )
            }
            let endpoint = try await PersistentMCPTestEndpoint.make(
                label: label,
                networkManager: manager,
                clientName: clientName,
                requiredToolNames: [MCPWindowToolName.readFile, MCPWindowToolName.manageSelection]
            )
            await manager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: .verified(
                    processID: Int(getpid()),
                    fingerprint: "test:verified:read-auto-selection-recovery"
                )
            )
            let bind = try await endpoint.callTool(
                name: "bind_context",
                arguments: ["op": "bind", "context_id": context.tabID.uuidString]
            )
            XCTAssertFalse(bind.rawJSON.contains("\"isError\":true"), bind.rawJSON)
            if let agentModeRunID {
                await manager.setRunPurpose(.agentModeRun, for: endpoint.connectionID)
                await manager.debugSeedConnectionRunRouting(
                    connectionID: endpoint.connectionID,
                    runID: agentModeRunID,
                    purpose: .agentModeRun,
                    windowID: context.window.windowID
                )
                let routing = AppDomainRuntimeComposition.shared.runtime.routingCoordinator
                let registration = try await routing.currentRegistration(connectionID: endpoint.connectionID)
                let outcome = await routing.bind(
                    connection: registration,
                    binding: .runScoped(
                        runID: agentModeRunID,
                        context: .init(workspaceID: context.workspaceID, contextID: context.tabID)
                    ),
                    operationID: UUID()
                )
                XCTAssertTrue(
                    outcome.disposition == .applied || outcome.disposition == .unchanged,
                    outcome.diagnostic ?? "Domain run routing was not established"
                )
            }
            await context.window.mcpServer.domainRoutingPublishTask?.value
            return endpoint
        }

        private static func activateWorkspace(_ context: PersistentMCPTestContext) async throws {
            let workspace = try XCTUnwrap(
                context.window.workspaceManager.workspaces.first { $0.id == context.workspaceID }
            )
            await context.window.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "MCPReadAutoSelectionRecoveryIntegrationTests"
            )
            context.window.promptManager.loadComposeTabsFromWorkspace(
                workspace
            )
        }

        static func cleanupEndpoint(
            _ endpoint: PersistentMCPTestEndpoint,
            manager: ServerNetworkManager
        ) async {
            await manager.debugSetDomainPeerIdentityForTesting(
                connectionID: endpoint.connectionID,
                identity: nil
            )
            endpoint.client.close()
            await endpoint.connectionManager.stop()
            await manager.debugRemoveConnection(endpoint.connectionID)
            await manager.clearClientConnectionPolicy(for: endpoint.clientName)
            await manager.debugClearPersistedRoutingState(for: endpoint.clientName)
        }

        private static func storedSelection(_ context: PersistentMCPTestContext) -> StoredSelection? {
            context.window.workspaceManager.composeTab(
                for: WorkspaceSelectionIdentity(workspaceID: context.workspaceID, tabID: context.tabID)
            )?.selection
        }

        private static func toolResultText(_ response: PersistentMCPTestRPCResponse) throws -> String {
            let object = try MCPWindowTestSupport.responseObject(from: response)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            return try XCTUnwrap(content.first?["text"] as? String)
        }
    }

    /// Holds each of the first `heldCount` selection applies at its own gate until that apply is released, so a
    /// test can end stuck applies one at a time.
    private actor SelectionApplyHolds {
        private let heldCount: Int
        private var entered = 0
        private var released: Set<Int> = []
        private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

        init(heldCount: Int) {
            self.heldCount = heldCount
        }

        func enter() async {
            entered += 1
            let index = entered
            guard index <= heldCount, !released.contains(index) else { return }
            await withCheckedContinuation { waiters[index] = $0 }
        }

        func enteredCount() -> Int {
            entered
        }

        func waitUntilEntered(count expected: Int, timeout: Duration = .seconds(10)) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while entered < expected {
                guard clock.now < deadline else {
                    throw SelectionApplyHoldError.didNotEnter(expected: expected, actual: entered)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func release(_ index: Int) {
            released.insert(index)
            waiters.removeValue(forKey: index)?.resume()
        }

        func releaseAll() {
            for index in 1 ... max(heldCount, 1) {
                release(index)
            }
        }
    }

    private enum SelectionApplyHoldError: Error {
        case didNotEnter(expected: Int, actual: Int)
    }

    /// Read auto-selection lane events for one tab, so a test can wait for a drain to start waiting or
    /// for a held worker to stop without polling. An expectation is fulfilled by the first matching
    /// event after it is requested.
    private final class SelectionLaneProbe: @unchecked Sendable {
        private struct Trigger: Hashable {
            let kind: MCPReadFileAutoSelectionDiagnosticEvent.Kind
            let lane: MCPReadFileAutoSelectionDiagnosticEvent.Lane
        }

        private let windowID: Int
        private let workspaceID: UUID
        private let tabID: UUID
        private let lock = NSLock()
        private var pending: [Trigger: XCTestExpectation] = [:]

        @MainActor
        init(context: PersistentMCPTestContext) {
            windowID = context.window.windowID
            workspaceID = context.workspaceID
            tabID = context.tabID
        }

        func expect(
            _ kind: MCPReadFileAutoSelectionDiagnosticEvent.Kind,
            on lane: MCPReadFileAutoSelectionDiagnosticEvent.Lane
        ) -> XCTestExpectation {
            let expectation = XCTestExpectation(description: "the \(lane.rawValue) lane reports \(kind.rawValue)")
            lock.withLock { pending[Trigger(kind: kind, lane: lane)] = expectation }
            return expectation
        }

        func record(_ event: MCPReadFileAutoSelectionDiagnosticEvent) {
            guard event.windowID == windowID, event.workspaceID == workspaceID, event.tabID == tabID else { return }
            let expectation = lock.withLock { pending.removeValue(forKey: Trigger(kind: event.kind, lane: event.lane)) }
            expectation?.fulfill()
        }
    }

    @MainActor
    private final class OracleSendCounter {
        var count = 0
    }
#endif
