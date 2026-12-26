import Foundation
import MCP
@testable import RepoPromptApp
import XCTest

@MainActor
final class ContextBuilderNestedSelectionFrozenReviewTests: XCTestCase {
    private enum InitialReviewResolution: Equatable {
        case available
        case deferred
        case unavailable
    }

    func testNestedSetReusesAvailableReviewContextWithoutWatchdogDetachment() async throws {
        try await assertNestedSetReusesFrozenReviewContext(name: "available-review", initialResolution: .available)
    }

    func testNestedSetReusesDeferredReviewContextWithoutWatchdogDetachment() async throws {
        try await assertNestedSetReusesFrozenReviewContext(name: "deferred-review", initialResolution: .deferred)
    }

    func testNestedSetReusesUnavailableReviewContextWithoutWatchdogDetachment() async throws {
        try await assertNestedSetReusesFrozenReviewContext(name: "unavailable-review", initialResolution: .unavailable)
    }

    /// Discovery `git` calls that name no repository follow the run's frozen review target when
    /// the run's tab snapshot has one, with or without an Agent session. A run started from the
    /// Context Builder panel has none: without an Agent session it keeps the first-root default,
    /// and in an Agent session's tab it is refused.
    func testImplicitGitTargetFollowsFrozenTargetAndKeepsPanelRunDefault() {
        let frozen = ContextBuilderReviewTargetResolution.unavailable(.workspaceOrTabMismatch)
        let rows: [(label: String, sessionID: UUID?, tabOwned: Bool, frozen: ContextBuilderReviewTargetResolution?, expected: ContextBuilderReviewTargetResolution?)] = [
            ("context_builder run in a tab without an Agent session", nil, false, frozen, frozen),
            ("panel run in a tab without an Agent session", nil, false, nil, nil),
            ("panel run in an Agent session's tab", UUID(), false, nil, .unavailable(.missingFrozenTarget)),
            ("panel run in a tab with its own worktree scope", nil, true, nil, .unavailable(.missingFrozenTarget))
        ]
        for row in rows {
            let tabID = UUID()
            let snapshot = MCPServerViewModel.TabContextSnapshot(
                tabID: tabID,
                windowID: 1,
                workspaceID: UUID(),
                promptText: "",
                selection: StoredSelection(),
                selectedMetaPromptIDs: [],
                tabName: "Discovery",
                runID: UUID(),
                activeAgentSessionID: row.sessionID,
                worktreeOwnerID: row.tabOwned ? tabID : nil,
                contextBuilderReviewTargetResolution: row.frozen,
                explicitlyBound: false
            )
            let target = MCPServerViewModel.implicitContextBuilderGitTarget(
                for: .init(snapshot: snapshot, source: .runInstall)
            )
            XCTAssertEqual(target, row.expected, row.label)
        }
    }

    /// A freeze from outside Agent Mode refuses a tab whose workspace has a root that isn't
    /// loaded, even when the tab's Agent session binds a loaded root to a worktree. The worktree
    /// projection checks only the bound roots, so it would otherwise cover whatever roots the
    /// visible workspace has loaded.
    func testOutsideBoundFreezeRefusesWorkspaceWithUnloadedRoot() async throws {
        let fixture = try await makeSelectionFixture(name: "outside-bound-unloaded-root")
        defer { fixture.cleanup() }
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("outside-bound-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }
        let unloadedRoot = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("outside-bound-unloaded-\(UUID().uuidString)", isDirectory: true)

        var context = try fixture.makeContext(selection: StoredSelection())
        context.applyFileToolLookupSource(AgentWorkspaceLookupContextSource(
            activeAgentSessionID: UUID(),
            worktreeBindingState: .hydrated([AgentSessionWorktreeBinding(
                id: "outside-bound-binding",
                repositoryID: "outside-bound-repository",
                repoKey: fixture.root.path,
                logicalRootPath: fixture.root.path,
                worktreeID: "outside-bound-worktree",
                worktreeRootPath: worktree.path,
                source: "test"
            )])
        ))
        let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        do {
            _ = try await ContextBuilderWorkspaceContext.resolve(
                from: context,
                requiresParentAgentRun: false,
                workspaceRepoPaths: [fixture.root.path, unloadedRoot.path],
                workspaceDirectoryPath: fixture.window.workspaceManager.workspaceDirectory(for: workspace).path,
                store: fixture.window.promptManager.workspaceFileContextStore
            )
            XCTFail("The freeze accepted a workspace with a root that isn't loaded")
        } catch let error as ContextBuilderWorkspaceContextError {
            XCTAssertEqual(error, .unavailableWorkspaceProjection)
        }
    }

    private func assertNestedSetReusesFrozenReviewContext(
        name: String,
        initialResolution: InitialReviewResolution
    ) async throws {
        let fixture = try await makeSelectionFixture(name: name, gitBacked: true)
        defer { fixture.cleanup() }
        let source = switch initialResolution {
        case .available:
            StoredSelection(selectedPaths: [fixture.fileA.path])
        case .deferred:
            StoredSelection()
        case .unavailable:
            StoredSelection(selectedPaths: [fixture.root.appendingPathComponent("Missing.swift").path])
        }
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(source)

        var parentContext = try fixture.makeContext(selection: source)
        parentContext.applyFileToolLookupSource(AgentWorkspaceLookupContextSource(
            activeAgentSessionID: UUID(),
            worktreeBindingState: .hydrated([])
        ))
        let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        let workspaceContext = try await ContextBuilderWorkspaceContext.resolve(
            from: parentContext,
            requiresParentAgentRun: true,
            workspaceRepoPaths: [fixture.root.path],
            workspaceDirectoryPath: fixture.window.workspaceManager.workspaceDirectory(for: workspace).path,
            store: fixture.window.promptManager.workspaceFileContextStore
        )
        let unavailableReason: ContextBuilderReviewTargetUnavailableReason?
        switch workspaceContext.reviewTargetResolution {
        case .available where initialResolution == .available:
            unavailableReason = nil
        case .deferred where initialResolution == .deferred:
            unavailableReason = nil
        case let .unavailable(reason) where initialResolution == .unavailable:
            unavailableReason = reason
        case .available, .deferred, .unavailable:
            return XCTFail("Unexpected initial review-target resolution")
        }
        fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID] =
            workspaceContext.nestedDiscoveryTabContext(
                runID: fixture.runID,
                promptText: parentContext.promptText,
                usedAgentOutputAsPrompt: parentContext.usedAgentOutputAsPrompt
            )
        fixture.window.mcpServer.setRequestMetadataOverrideForTesting(fixture.metadata)

        let legacyFreezeGate = ContextBuilderTestGate()
        fixture.window.mcpServer.setContextBuilderBeforeLegacySelectionReviewFreezeForTesting {
            await legacyFreezeGate.wait()
        }
        defer {
            fixture.window.mcpServer.setContextBuilderBeforeLegacySelectionReviewFreezeForTesting(nil)
            fixture.window.mcpServer.setRequestMetadataOverrideForTesting(nil)
        }

        let tools = await fixture.window.mcpServer.windowMCPToolCatalogService.tools
        let tool = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.manageSelection })
        let clock = ContinuousClock()
        let origin = clock.now
        let environment = MCPToolExecutionWatchdogEnvironment(
            now: { origin.duration(to: clock.now) },
            sleep: { try await Task.sleep(for: $0) }
        )
        do {
            _ = try await MCPToolExecutionWatchdog.execute(
                deadline: .seconds(1),
                cancellationGrace: .milliseconds(100),
                cleanupDisposition: .detachAndSettle,
                environment: environment
            ) {
                try await tool([
                    "op": .string("set"),
                    "paths": .array([.string(fixture.fileB.path)]),
                    "mode": .string("full")
                ])
            }
        } catch {
            await legacyFreezeGate.open()
            return XCTFail("nested manage_selection failed: \(error)")
        }
        await legacyFreezeGate.open()

        let legacyFreezeWasEntered = await legacyFreezeGate.entered
        XCTAssertFalse(legacyFreezeWasEntered)
        XCTAssertEqual(fixture.canonicalSelection, discovered)
        let finalContext = try XCTUnwrap(fixture.boundContext)
        if let unavailableReason {
            do {
                _ = try await workspaceContext.authorizeFinalReviewSelection(
                    finalContext.selection,
                    workspaceID: fixture.workspaceID,
                    tabID: fixture.tabID,
                    selectionRevision: finalContext.selectionRevision,
                    store: fixture.window.promptManager.workspaceFileContextStore
                )
                return XCTFail("Expected final review authorization to retain the initial rejection")
            } catch let error as ContextBuilderReviewTargetUnavailableReason {
                XCTAssertEqual(error, unavailableReason)
            }
            return
        }
        let authorization = try await workspaceContext.authorizeFinalReviewSelection(
            finalContext.selection,
            workspaceID: fixture.workspaceID,
            tabID: fixture.tabID,
            selectionRevision: finalContext.selectionRevision,
            store: fixture.window.promptManager.workspaceFileContextStore
        )
        let expectedOrigin: ContextBuilderReviewElectionOrigin = initialResolution == .available
            ? .initiallyAvailable
            : .deferred
        XCTAssertEqual(authorization.electionOrigin, expectedOrigin)
        let completion = await fixture.window.mcpServer.commitContextBuilderTabContext(
            connectionID: fixture.connectionID,
            expectedRunID: fixture.runID,
            authority: .init(ownsCommit: { true }, didWriteTab: { _ in })
        )
        XCTAssertEqual(completion.outcome, .committed)
        XCTAssertEqual(completion.committedTab?.tab.selection, discovered)
    }
}

@MainActor
final class ContextBuilderSelectionTransactionTests: XCTestCase {
    func testContextBuilderToolMutationPublishesCanonicalSelectionImmediately() async throws {
        let fixture = try await makeFixture(name: "immediate")
        defer { fixture.cleanup() }
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(source)
        let context = try fixture.installContext(selection: source)

        let verification = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: context.withSelection(discovered)),
            metadata: fixture.metadata,
            mutated: true
        )

        XCTAssertTrue(verification?.isVerified == true)
        XCTAssertEqual(verification?.canonicalSelection, discovered)
        XCTAssertEqual(fixture.canonicalSelection, discovered)
        XCTAssertEqual(fixture.boundContext?.selection, discovered)
    }

    func testSuccessfulEarlierToolMutationSurvivesLaterDiscoveryFailure() async throws {
        let fixture = try await makeFixture(name: "failure")
        defer { fixture.cleanup() }
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(source)
        let context = try fixture.installContext(selection: source)

        _ = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: context.withSelection(discovered)),
            metadata: fixture.metadata,
            mutated: true
        )
        fixture.window.mcpServer.removeTabContext(
            forConnectionID: fixture.connectionID,
            clientName: nil,
            windowID: fixture.window.windowID,
            runID: fixture.runID
        )
        let failedCommit = await fixture.window.mcpServer.commitContextBuilderTabContext(
            connectionID: fixture.connectionID,
            expectedRunID: fixture.runID,
            authority: .init(ownsCommit: { true }, didWriteTab: { _ in })
        )

        guard case .missingFinalContext = failedCommit.outcome else {
            return XCTFail("Expected the failed discovery to have no terminal context")
        }
        XCTAssertEqual(fixture.canonicalSelection, discovered)
    }

    func testContextBuilderAndOrdinaryAgentMutationsUseSameCanonicalPath() async throws {
        let fixture = try await makeFixture(name: "shared-path")
        defer { fixture.cleanup() }
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let first = StoredSelection(selectedPaths: [fixture.fileB.path])
        let second = StoredSelection(selectedPaths: [fixture.fileC.path])
        try await fixture.seedCanonical(source)

        let contextBuilderContext = try fixture.installContext(selection: source)
        let firstVerification = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: contextBuilderContext.withSelection(first)),
            metadata: fixture.metadata,
            mutated: true
        )
        let ordinaryAgentContext = try XCTUnwrap(fixture.boundContext)
        let secondVerification = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: ordinaryAgentContext.withSelection(second)),
            metadata: fixture.metadata,
            mutated: true
        )

        XCTAssertEqual(firstVerification?.canonicalSelection, first)
        XCTAssertEqual(secondVerification?.canonicalSelection, second)
        XCTAssertEqual(fixture.canonicalSelection, second)
    }

    func testDeferredUISnapshotCannotClobberImmediateCanonicalPublication() async throws {
        let fixture = try await makeFixture(name: "ui-fence")
        defer { fixture.cleanup() }
        await fixture.window.promptManager.switchComposeTab(fixture.tabID)
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(source)
        let context = try fixture.installContext(selection: source)

        _ = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: context.withSelection(discovered)),
            metadata: fixture.metadata,
            mutated: true
        )

        XCTAssertEqual(
            fixture.window.selectionCoordinator.selectionForActiveUISnapshot(
                source,
                tabID: fixture.tabID
            ),
            discovered,
            "A UI snapshot queued before the tool mutation must not revoke canonical selection"
        )
        XCTAssertEqual(fixture.canonicalSelection, discovered)
    }

    func testOraclePackagingObservesImmediateCanonicalContextBuilderSelection() async throws {
        let fixture = try await makeFixture(name: "oracle-packaging")
        defer { fixture.cleanup() }
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(source)
        let context = try fixture.installContext(selection: source)

        _ = await fixture.window.mcpServer.persistResolvedTabContextSnapshot(
            .init(snapshot: context.withSelection(discovered)),
            metadata: fixture.metadata,
            mutated: true
        )

        let stabilized = await fixture.window.mcpServer.stabilizedVirtualContext(for: context)
        let packaging = OracleViewModel.OracleSendPackagingContext(
            sourceTabID: stabilized.tabID,
            sourceWorkspaceID: stabilized.workspaceID,
            sourceSelectionRevision: stabilized.selectionRevision,
            sourceAgentSessionID: stabilized.activeAgentSessionID,
            sourceAgentRunID: stabilized.runID,
            promptText: stabilized.promptText,
            selection: stabilized.selection,
            lookupContext: stabilized.frozenLookupContext,
            reviewGitContext: .automaticOnly(base: "HEAD"),
            provenance: .direct
        )

        XCTAssertEqual(packaging.selection, discovered)
        XCTAssertFalse(packaging.selection.selectedPaths.contains(fixture.fileA.path))
    }

    func testDiscoveryCommitsOnlyToItsBoundTab() async throws {
        let fixture = try await makeFixture(name: "bound-tab")
        defer { fixture.cleanup() }
        let manager = fixture.window.workspaceManager
        let editor = fixture.window.promptManager
        let server = fixture.window.mcpServer
        await editor.switchComposeTab(fixture.tabID)
        editor.promptText = "Starting prompt"
        editor.setActiveFilesTab(.selected, source: .user)
        await editor.applyContextBuilderOverrides(.init(useOverridePrompt: true, overridePromptText: "Starting override"))
        manager.publishActiveComposeTabSnapshot()
        let target = try XCTUnwrap(manager.activeWorkspace)
        XCTAssertEqual(target.activeComposeTabID, fixture.tabID)
        let discovered = StoredSelection(selectedPaths: [fixture.fileB.path])
        _ = try fixture.installContext(selection: discovered)

        let visibleTab = ComposeTabState(
            name: "Visible",
            selection: StoredSelection(selectedPaths: [fixture.fileA.path]),
            promptText: "Visible draft",
            contextOverrides: .init(useOverridePrompt: true, overridePromptText: "Visible override")
        )
        let visible = WorkspaceModel(
            name: "Visible workspace", repoPaths: [fixture.root.path],
            composeTabs: [visibleTab], activeComposeTabID: visibleTab.id
        )
        manager.workspaces.append(visible)
        manager.setWorkspaceEphemeral(target.id, false)
        defer {
            for workspace in [target, visible] {
                manager.setWorkspaceEphemeral(workspace.id, true)
                try? FileManager.default.removeItem(at: manager.workspaceDirectory(for: workspace))
            }
        }
        let switched = await manager.switchWorkspace(to: visible)
        XCTAssertTrue(switched.didSwitch)
        XCTAssertEqual(editor.promptText, visibleTab.promptText)
        let files = fixture.window.workspaceFilesViewModel
        await files.waitForPendingPresentationTasks()
        let fileTabID = files.currentTabIDForDebugOwnerTrace
        let visibleSelection = files.snapshotSelection()

        _ = try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
            try await server.updateCurrentTabContext(toolName: MCPWindowToolName.prompt) { $0.promptText = "" }
        }
        XCTAssertEqual(editor.promptText, visibleTab.promptText)
        let result = await server.commitContextBuilderTabContext(
            connectionID: fixture.connectionID,
            expectedRunID: fixture.runID,
            authority: .init(ownsCommit: { true }, didWriteTab: { _ in }),
            promptFallback: "Discovery result"
        )
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(editor.activeComposeTabID, visibleTab.id)
        XCTAssertEqual(editor.promptText, visibleTab.promptText)
        XCTAssertEqual(editor.currentContextBuilderOverridesSnapshot(), visibleTab.contextOverrides)
        XCTAssertEqual(files.currentTabIDForDebugOwnerTrace, fileTabID)
        XCTAssertEqual(files.snapshotSelection(), visibleSelection)

        manager.markWorkspaceDirty()
        await manager.pollAndSaveStateAsync()
        let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
            at: manager.workspaceFileURL(for: visible), scheduleNormalizationWriteback: false
        )
        let savedTab = try XCTUnwrap(saved.composeTabs.first { $0.id == visibleTab.id })
        XCTAssertEqual(savedTab.promptText, visibleTab.promptText)
        XCTAssertEqual(savedTab.contextOverrides, visibleTab.contextOverrides)
        XCTAssertEqual(savedTab.selection, visibleTab.selection)

        let returned = await manager.switchWorkspace(to: target, saveState: false)
        XCTAssertTrue(returned.didSwitch)
        XCTAssertEqual(editor.activeComposeTabID, fixture.tabID)
        XCTAssertEqual(editor.promptText, "Discovery result")
        XCTAssertEqual(editor.currentContextBuilderOverridesSnapshot(), ContextBuilderOverrides())
        XCTAssertEqual(editor.storedActiveSubView, .selected)
        XCTAssertEqual(fixture.canonicalSelection, discovered)
    }

    func testDiscoveryUpdatesTheEditorWhenItsTabIsVisible() async throws {
        let fixture = try await makeFixture(name: "visible-tab")
        defer { fixture.cleanup() }
        await fixture.window.promptManager.switchComposeTab(fixture.tabID)
        _ = try fixture.installContext(selection: StoredSelection())

        let result = await fixture.window.mcpServer.commitContextBuilderTabContext(
            connectionID: fixture.connectionID,
            expectedRunID: fixture.runID,
            authority: .init(ownsCommit: { true }, didWriteTab: { _ in }),
            promptFallback: "Discovery result"
        )

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(fixture.window.promptManager.promptText, "Discovery result")
    }

    func testTerminalCommitPreservesNewerCanonicalSelection() async throws {
        let fixture = try await makeFixture(name: "terminal-fence")
        defer { fixture.cleanup() }
        let source = StoredSelection(selectedPaths: [fixture.fileA.path])
        let newer = StoredSelection(selectedPaths: [fixture.fileC.path])
        try await fixture.seedCanonical(source)
        let staleRunContext = try fixture.installContext(selection: source)

        _ = await fixture.window.selectionCoordinator.persistSelection(
            newer,
            for: fixture.identity,
            source: .runtimeMutation,
            mirrorToUIIfActive: false
        )
        fixture.window.mcpServer.tabContextByConnectionID[fixture.connectionID] = staleRunContext

        let result = await fixture.window.mcpServer.commitContextBuilderTabContext(
            connectionID: fixture.connectionID,
            expectedRunID: fixture.runID,
            authority: .init(ownsCommit: { true }, didWriteTab: { _ in })
        )

        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(result.committedTab?.tab.selection, newer)
        XCTAssertEqual(fixture.canonicalSelection, newer)
    }

    private func makeFixture(name: String) async throws -> Fixture {
        try await makeSelectionFixture(name: name)
    }
}

@MainActor
final class ManageSelectionSliceValidationTests: XCTestCase {
    func testMalformedSliceFailsTheCallAndLeavesSelectionUnchanged() async throws {
        let fixture = try await makeSelectionFixture(name: "malformed-slice")
        defer { fixture.cleanup() }
        let seed = StoredSelection(
            selectedPaths: [fixture.fileA.path],
            slices: [fixture.fileA.path: [LineRange(start: 1, end: 2), LineRange(start: 4, end: 6)]]
        )
        try await fixture.seedCanonical(seed)
        _ = try fixture.installContext(selection: seed)
        let seedRevision = fixture.selectionRevision
        fixture.window.mcpServer.setRequestMetadataOverrideForTesting(fixture.metadata)
        defer { fixture.window.mcpServer.setRequestMetadataOverrideForTesting(nil) }
        let tools = await fixture.window.mcpServer.windowMCPToolCatalogService.tools
        let tool = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.manageSelection })

        let missingEnd: Value = .array([.object([
            "path": .string(fixture.fileA.path),
            "ranges": .array([.object(["start_line": .int(5)])])
        ])])
        // Removing a slice whose ranges end up empty clears every slice of the file.
        let nonObjectRange: Value = .array([.object([
            "path": .string(fixture.fileA.path),
            "ranges": .array([.int(7)])
        ])])
        let validSibling: Value = .array([.string(fixture.fileB.path)])
        let missingEndMessage = "Invalid selection inputs: Invalid slice range for path '\(fixture.fileA.path)': end_line is required; expected ranges: [{start_line, end_line}]."
        let rows: [(label: String, args: [String: Value], message: String)] = [
            ("add beside a valid path", ["op": .string("add"), "paths": validSibling, "slices": missingEnd, "strict": .bool(false)], missingEndMessage),
            ("strict add beside a valid path", ["op": .string("add"), "paths": validSibling, "slices": missingEnd, "strict": .bool(true)], missingEndMessage),
            ("remove from a sliced file", ["op": .string("remove"), "slices": missingEnd, "strict": .bool(false)], missingEndMessage),
            ("get", ["op": .string("get"), "slices": missingEnd], missingEndMessage),
            (
                "remove a non-object range",
                ["op": .string("remove"), "slices": nonObjectRange, "strict": .bool(false)],
                "Invalid selection inputs: Invalid slice range for path '\(fixture.fileA.path)': each range must be an object; expected ranges: [{start_line, end_line}]."
            )
        ]

        for row in rows {
            do {
                _ = try await tool(row.args)
                XCTFail("Expected invalid params: \(row.label)")
            } catch let error as MCPError {
                if case let .invalidParams(message) = error {
                    XCTAssertEqual(message, row.message, row.label)
                } else {
                    XCTFail("Expected MCPError.invalidParams for \(row.label), got \(error)")
                }
            } catch {
                XCTFail("Expected MCPError.invalidParams for \(row.label), got \(error)")
            }
            XCTAssertEqual(fixture.canonicalSelection, seed, row.label)
            XCTAssertEqual(fixture.boundContext?.selection, seed, row.label)
            XCTAssertEqual(fixture.selectionRevision, seedRevision, row.label)
        }
    }

    func testValidRangeIsPublishedCanonically() async throws {
        let fixture = try await makeSelectionFixture(name: "valid-slice", gitBacked: true)
        defer { fixture.cleanup() }
        try (1 ... 10).map { "// line \($0)" }.joined(separator: "\n")
            .write(to: fixture.fileA, atomically: true, encoding: .utf8)
        let seed = StoredSelection(selectedPaths: [fixture.fileB.path])
        try await fixture.seedCanonical(seed)
        _ = try fixture.installContext(selection: seed)
        fixture.window.mcpServer.setRequestMetadataOverrideForTesting(fixture.metadata)
        defer { fixture.window.mcpServer.setRequestMetadataOverrideForTesting(nil) }
        let tools = await fixture.window.mcpServer.windowMCPToolCatalogService.tools
        let tool = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.manageSelection })

        _ = try await tool([
            "op": .string("add"),
            "slices": .array([.object([
                "path": .string(fixture.fileA.path),
                "ranges": .array([.object(["start_line": .int(3), "end_line": .int(7), "description": .string("focus")])])
            ])])
        ])
        let getResult = try await tool(["op": .string("get"), "view": .string("files")])
        let reply = try JSONDecoder().decode(ToolResultDTOs.SelectionReply.self, from: JSONEncoder().encode(getResult))

        XCTAssertEqual(fixture.canonicalSelection?.slices, [fixture.fileA.path: [LineRange(start: 3, end: 7, description: "focus")]])
        XCTAssertEqual(reply.fileSlices?.map(\.ranges), [[ToolResultDTOs.LineRangeDTO(startLine: 3, endLine: 7, description: "focus")]])
    }
}

/// An automatic name replaces a tab's name only while the tab still has a default name.
@MainActor
final class AutomaticTabNamingTests: XCTestCase {
    func testAutomaticNameReplacesOnlyADefaultName() async throws {
        let fixture = try await makeSelectionFixture(name: "default-names")
        defer { fixture.cleanup() }
        let promptManager = fixture.window.promptManager
        let manager = fixture.window.workspaceManager

        // One background tab per row, because the rename can't set an empty name.
        func makeTab(named name: String) async throws -> UUID {
            let created = await promptManager.createBackgroundComposeTab(strategy: .blank, name: name)
            return try XCTUnwrap(created).id
        }
        func storedTab(_ id: UUID) throws -> ComposeTabState {
            try XCTUnwrap(manager.composeTab(with: id))
        }

        let defaultNames = [
            "", " \n\t", "T17", "New Chat", "  new   CHAT\n", "Untitled Chat", "Untitled", "Agent Session", "New Session"
        ]
        for name in defaultNames {
            let id = try await makeTab(named: name)
            XCTAssertTrue(promptManager.renameComposeTab(id, to: "Review plan", onlyIfDefaultName: true), "\(name.debugDescription) is a default name")
            XCTAssertEqual(try storedTab(id).name, "Review plan", name.debugDescription)
        }

        let chosenNames = ["Chosen", "T", "T2 review", "T2 (handoff)", "New Chat about support", "Untitled Chat about support"]
        for name in chosenNames {
            let id = try await makeTab(named: name)
            let before = try storedTab(id)
            XCTAssertFalse(promptManager.renameComposeTab(id, to: "Review plan", onlyIfDefaultName: true), "\(name) is a chosen name")
            let after = try storedTab(id)
            XCTAssertEqual(after.name, name)
            XCTAssertEqual(after.lastModified, before.lastModified, "A refusal writes nothing: \(name)")
        }

        let numbered = try await makeTab(named: "T17")
        XCTAssertFalse(promptManager.renameComposeTab(numbered, to: "New Chat", onlyIfDefaultName: true))
        XCTAssertFalse(promptManager.renameComposeTab(numbered, to: "T5", onlyIfDefaultName: true))
        XCTAssertEqual(try storedTab(numbered).name, "T17")

        XCTAssertFalse(promptManager.renameComposeTab(UUID(), to: "Review plan", onlyIfDefaultName: true))
        XCTAssertFalse(promptManager.renameComposeTab(UUID(), to: "Review plan"))

        let chosen = try await makeTab(named: "Chosen")
        XCTAssertTrue(promptManager.renameComposeTab(chosen, to: "Renamed by hand"))
        XCTAssertEqual(try storedTab(chosen).name, "Renamed by hand")
    }

    func testTaskNameKeepsANameChosenAfterTheRunStarted() async throws {
        let fixture = try await makeSelectionFixture(name: "task-name")
        defer { fixture.cleanup() }
        let promptManager = fixture.window.promptManager

        // The run's context copies the tab's name, so the name I choose comes after it.
        XCTAssertTrue(promptManager.renameComposeTab(fixture.tabID, to: "T2"))
        _ = try fixture.installContext(selection: StoredSelection())
        XCTAssertTrue(promptManager.renameComposeTab(fixture.tabID, to: "Chosen"))

        let first = "<taskname=\"Generated\"/>\nReview saving."
        try await storePrompt(first, in: fixture)
        XCTAssertEqual(tabName(fixture), "Chosen")
        XCTAssertEqual(tabPrompt(fixture), first, "The prompt is stored with its tag whether or not the name applied")

        // An unchanged prompt skips the task name, so this prompt differs from the first.
        XCTAssertTrue(promptManager.renameComposeTab(fixture.tabID, to: "T3"))
        let second = "<taskname=\"Second\"/>\nReview saving again."
        try await storePrompt(second, in: fixture)
        XCTAssertEqual(tabName(fixture), "Second", "The same call names a tab that has a default name")
        XCTAssertEqual(tabPrompt(fixture), second)
    }

    func testSetStatusNamesADefaultSessionOnceAndARefusalChangesNothing() async throws {
        let fixture = try await makeSelectionFixture(name: "set-status")
        defer { fixture.cleanup() }
        let sessionID = UUID()
        let session = try installSession(sessionID, in: fixture)
        _ = try fixture.installContext(selection: StoredSelection(), activeAgentSessionID: sessionID)
        // The tool asks the network manager, not the request metadata, whether this is an Agent Mode run.
        await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: fixture.connectionID)
        addTeardownBlock { @MainActor [connectionID = fixture.connectionID] in
            session.saveDebounceTask?.cancel()
            await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connectionID)
        }
        let tools = await fixture.window.mcpServer.windowMCPTools
        let setStatus = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.setStatus })
        func reply(to name: String) async throws -> Value {
            try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
                try await setStatus(["session_name": .string(name)])
            }
        }
        let contextID = Value.string(fixture.tabID.uuidString)
        func assertRefused(_ name: String, line: UInt = #line) async throws {
            let before = settledState(fixture, session, sessionID)
            let answer = try await reply(to: name)
            XCTAssertEqual(answer, ["ok": true, "context_id": contextID, "session_name_applied": false], line: line)
            XCTAssertEqual(namingState(fixture, session, sessionID), before, line: line)
        }

        try await assertRefused("Generated title")
        XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "T2"))
        try await assertRefused("New Chat")
        try await assertRefused("")
        let applied = try await reply(to: "  Review   plan ")
        XCTAssertEqual(applied, ["ok": true, "context_id": contextID, "session_name_applied": true, "session_name": "Review plan"])
        XCTAssertEqual(tabName(fixture), "Review plan")
        XCTAssertEqual(fixture.window.agentModeViewModel.ownerValidatedSessionIndex[sessionID]?.name, "Review plan")
        try await assertRefused("Second title")

        XCTAssertNotNil(fixture.window.agentModeViewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        ))
        do {
            _ = try await reply(to: "After replacement")
            XCTFail("A call for a replaced session throws")
        } catch MCPError.invalidParams {}
    }

    func testSetStatusMatchesTheSessionIDCheckBeforeARename() async throws {
        let fixture = try await makeSelectionFixture(name: "session-id")
        defer { fixture.cleanup() }
        let agentMode = fixture.window.agentModeViewModel
        let server = fixture.window.mcpServer
        XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "T2"))
        _ = try fixture.installContext(selection: StoredSelection())
        let target = try await server.resolveAgentSessionLifecycleMutationTargetForTesting(connectionID: fixture.connectionID)
        XCTAssertNil(target.identity)
        XCTAssertEqual(try agentMode.renameSession(target: target, to: "First title"), "First title", "A tab without a session can be named")
        XCTAssertEqual(tabName(fixture), "First title")

        XCTAssertTrue(fixture.window.promptManager.renameComposeTab(fixture.tabID, to: "T2"))
        let sessionID = UUID()
        let session = try installSession(sessionID, in: fixture)
        addTeardownBlock { @MainActor in session.saveDebounceTask?.cancel() }
        let before = settledState(fixture, session, sessionID)
        XCTAssertNil(try agentMode.renameSession(target: target, to: "Review plan"), "The session IDs don't match")
        XCTAssertEqual(namingState(fixture, session, sessionID), before)

        do {
            _ = try await server.resolveAgentSessionLifecycleMutationTargetForTesting(connectionID: fixture.connectionID)
            XCTFail("The session IDs don't match")
        } catch MCPError.invalidParams {}
    }

    private func tabName(_ fixture: Fixture) -> String? {
        fixture.window.workspaceManager.composeTab(for: fixture.identity)?.name
    }

    private func tabPrompt(_ fixture: Fixture) -> String? {
        fixture.window.workspaceManager.composeTab(for: fixture.identity)?.promptText
    }

    private struct NamingState: Equatable {
        let tabName: String?
        let indexName: String?
        let isDirty: Bool
        let hasPendingSave: Bool
        let saveRequestGeneration: UInt64
    }

    private func namingState(_ fixture: Fixture, _ session: AgentModeViewModel.TabSession, _ sessionID: UUID) -> NamingState {
        NamingState(
            tabName: tabName(fixture),
            indexName: fixture.window.agentModeViewModel.ownerValidatedSessionIndex[sessionID]?.name,
            isDirty: session.isDirty,
            hasPendingSave: session.saveDebounceTask != nil,
            saveRequestGeneration: session.saveRequestGeneration
        )
    }

    /// Drops a pending save first, because one that finishes between two calls changes the state they compare.
    private func settledState(_ fixture: Fixture, _ session: AgentModeViewModel.TabSession, _ sessionID: UUID) -> NamingState {
        session.saveDebounceTask?.cancel()
        session.saveDebounceTask = nil
        session.isDirty = false
        return namingState(fixture, session, sessionID)
    }

    /// Gives the fixture's tab a live session whose ID is also on the stored tab and in the session index.
    private func installSession(_ sessionID: UUID, in fixture: Fixture) throws -> AgentModeViewModel.TabSession {
        let agentMode = fixture.window.agentModeViewModel
        let session = AgentModeViewModel.TabSession(tabID: fixture.tabID)
        session.hasLoadedPersistedState = true
        agentMode.test_installLiveSession(session)
        XCTAssertNotNil(agentMode.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: true))
        let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        let entry = AgentSessionIndexEntry(
            id: sessionID, tabID: fixture.tabID, name: "Indexed", lastUserMessageAt: nil, savedAt: Date(),
            lastRunStateRaw: nil, itemCount: 0, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            autoEditEnabled: false, parentSessionID: nil, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        // The high epoch keeps the workspace activation the fixture leaves pending from replacing this index.
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 999)
        agentMode.test_installSessionIndexSnapshot([sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        return session
    }

    /// Sets the tab's prompt through the `prompt` tool, as a Context Builder run does.
    private func storePrompt(_ text: String, in fixture: Fixture) async throws {
        fixture.window.mcpServer.setRequestMetadataOverrideForTesting(fixture.metadata)
        defer { fixture.window.mcpServer.setRequestMetadataOverrideForTesting(nil) }
        let tools = await fixture.window.mcpServer.windowMCPToolCatalogService.tools
        let tool = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.prompt })
        _ = try await ServerNetworkManager.$currentConnectionID.withValue(fixture.connectionID) {
            try await tool(["op": .string("set"), "text": .string(text)])
        }
    }
}

@MainActor
private func makeSelectionFixture(name: String, gitBacked: Bool = false) async throws -> Fixture {
    let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
    GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
    let window = WindowState()
    GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
    WindowStatesManager.shared.registerWindowState(window)
    await window.workspaceManager.awaitInitialized()

    let reviewRepository = try gitBacked ? ReviewGitRepositoryFixture(name: name) : nil
    let root: URL
    if let reviewRepository {
        root = try reviewRepository.makeRepository(
            named: name,
            files: ["A.swift": "// A.swift", "B.swift": "// B.swift", "C.swift": "// C.swift"]
        )
    } else {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderSelectionTransactionTests-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in ["A.swift", "B.swift", "C.swift"] {
            try "// \(name)".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
    let files = ["A.swift", "B.swift", "C.swift"].map { root.appendingPathComponent($0) }
    let workspace = window.workspaceManager.createWorkspace(name: name, repoPaths: [root.path], ephemeral: true)
    await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: name)
    let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.id)
    let backgroundTab = await window.promptManager.createBackgroundComposeTab(
        strategy: .blank,
        name: "Transaction \(name)"
    )
    let tabID = try XCTUnwrap(backgroundTab?.id)
    return Fixture(
        window: window,
        root: root,
        workspaceID: workspaceID,
        tabID: tabID,
        fileA: files[0],
        fileB: files[1],
        fileC: files[2],
        reviewRepository: reviewRepository
    )
}

@MainActor
private struct Fixture {
    let window: WindowState
    let root: URL
    let workspaceID: UUID
    let tabID: UUID
    let fileA: URL
    let fileB: URL
    let fileC: URL
    let reviewRepository: ReviewGitRepositoryFixture?
    let connectionID = UUID()
    let runID = UUID()

    var identity: WorkspaceSelectionIdentity {
        .init(workspaceID: workspaceID, tabID: tabID)
    }

    var metadata: MCPServerViewModel.RequestMetadata {
        .init(
            connectionID: connectionID,
            clientName: "selection-transaction-test",
            windowID: window.windowID,
            runPurpose: .discoverRun
        )
    }

    var canonicalSelection: StoredSelection? {
        window.workspaceManager.composeTab(for: identity)?.selection
    }

    var boundContext: MCPServerViewModel.TabContextSnapshot? {
        window.mcpServer.tabContextByConnectionID[connectionID]
    }

    var selectionRevision: UInt64 {
        window.workspaceManager.selectionRevisionForMCP(workspaceID: workspaceID, tabID: tabID)
    }

    func seedCanonical(_ selection: StoredSelection) async throws {
        _ = await window.selectionCoordinator.persistSelection(
            selection,
            for: identity,
            source: .runtimeMutation,
            mirrorToUIIfActive: false
        )
        XCTAssertEqual(canonicalSelection, selection)
    }

    func installContext(selection: StoredSelection, activeAgentSessionID: UUID? = nil) throws -> MCPServerViewModel.TabContextSnapshot {
        let context = try makeContext(selection: selection, activeAgentSessionID: activeAgentSessionID)
        window.mcpServer.tabContextByConnectionID[connectionID] = context
        return context
    }

    func makeContext(selection: StoredSelection, activeAgentSessionID: UUID? = nil) throws -> MCPServerViewModel.TabContextSnapshot {
        let tab = try XCTUnwrap(window.workspaceManager.composeTab(for: identity))
        return MCPServerViewModel.TabContextSnapshot(
            tabID: tabID,
            windowID: window.windowID,
            workspaceID: workspaceID,
            promptText: tab.promptText,
            selection: selection,
            selectionRevision: selectionRevision,
            selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: tab.name,
            runID: runID,
            activeAgentSessionID: activeAgentSessionID,
            explicitlyBound: false
        )
    }

    func cleanup() {
        window.beginClose()
        WindowStatesManager.shared.unregisterWindowState(window)
        try? FileManager.default.removeItem(at: root)
    }
}

private extension MCPServerViewModel.TabContextSnapshot {
    func withSelection(_ selection: StoredSelection) -> Self {
        var copy = self
        copy.selection = selection
        return copy
    }
}
