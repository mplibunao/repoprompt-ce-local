import Foundation
import MCP
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class MCPWorkspaceScopedCursorModelParameterTests: XCTestCase {
    func testFixtureRootsUseUniqueUUIDPaths() throws {
        let first = try makeFixture()
        let second = try makeFixture()

        XCTAssertNotEqual(first.root, second.root)
    }

    /// [P2-f] A worktree-bound session's resume must acquire OpenCode metadata for the
    /// session's effective working directory, not the workspace repo root — the two can carry
    /// different OpenCode configs. The injected provider captures the workspace it was asked
    /// about, proving resume routes the right path all the way to acquisition.
    /// One consolidated full resume integration: a worktree-bound resumed session acquires
    /// OpenCode metadata for the session's EFFECTIVE working directory (not the repo root) AND
    /// persists the validated selection. The worktree is a REAL git worktree (deterministic,
    /// not an empty `.git` directory that needs a skip), and the catalog is seeded so the
    /// validation/serialization gate sees the selected model.
    func testResumeAcquiresForEffectiveWorktreeAndPersistsSelection() async throws {
        let fixture = try makeFixture()

        // Deterministic real worktree: a genuine repo + `git worktree add`, so the runtime
        // resolver's on-disk validation of the bound worktree root passes. Identity fields are
        // opaque fixture IDs — effective-workspace resolution is driven by the path pair.
        let git = try ReviewGitRepositoryFixture()
        let logicalRoot = try git.makeRepository(named: "logical", files: ["README.md": "fixture"])
        let worktree = fixture.root.appendingPathComponent("linked-worktree", isDirectory: true)
        try git.runGit(["worktree", "add", "--detach", worktree.path, "HEAD"], at: logicalRoot)

        let window = try await makeWindow(name: "OpenCode worktree resume", root: logicalRoot)
        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sessionID = UUID()
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .openCode
        session.selectedModelRaw = "ollama-cloud/kimi-k3"
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            compareAndSetInWorkspaceID: workspace.id
        ))
        // Bind the session to the worktree whose logical root is the workspace repo path; the
        // effective workspace path must then be the worktree root, not `repoPaths.first`.
        session.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: UUID().uuidString,
                repositoryID: "fixture-repository",
                repoKey: workspace.repoPaths.first ?? logicalRoot.path,
                logicalRootPath: logicalRoot.path,
                worktreeID: "fixture-worktree",
                worktreeRootPath: worktree.path,
                source: "test"
            )
        ]

        // Seed the catalog with the OpenCode model so validation/serialization see it.
        registerOpenCodeModel()

        // The injected provider captures the workspace path it was invoked with.
        actor WorkspaceCapture {
            var paths: [String?] = []

            func record(_ path: String?) {
                paths.append(path)
            }
        }
        let capture = WorkspaceCapture()
        let provider: AgentMCPModelParameterSupport.OneShotObservationProvider = { workspacePath, modelRaw, _ in
            await capture.record(workspacePath)
            return OpenCodeACPModelParameterSnapshot(
                key: OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw),
                state: .available(ACPModelParameterSet(
                    baseModelRaw: modelRaw,
                    parameters: [
                        .init(
                            kind: .thinking,
                            configID: "effort",
                            displayName: "Effort",
                            choices: [
                                .init(rawValue: "low", displayName: "Low"),
                                .init(rawValue: "high", displayName: "High")
                            ],
                            currentValueRaw: "low"
                        )
                    ]
                )),
                updatedAt: Date()
            )
        }
        let service = makeManageService(
            window: window,
            openCodeOneShotObservationProvider: provider
        )

        _ = try await service.execute(args: [
            "op": .string("resume_session"),
            "session_id": .string(sessionID.uuidString),
            "model_parameters": .array([
                .object([
                    "config_id": .string("effort"),
                    "value": .string("high")
                ])
            ])
        ])

        // (1) The acquired directory: validation-stage acquisition must use the session's
        //     effective worktree root, never the repo root.
        let capturedPaths = await capture.paths
        XCTAssertEqual(
            capturedPaths.compactMap(\.self),
            [worktree.standardizedFileURL.path],
            "resume must acquire OpenCode metadata for the session's effective worktree root"
        )
        // (2) The persisted selection: the store gate then accepts and stores it.
        XCTAssertEqual(
            session.acpModelParameterSelections,
            [
                ACPModelParameterSelection(
                    providerID: .openCode,
                    baseModelRaw: "ollama-cloud/kimi-k3",
                    kind: .thinking,
                    configID: "effort",
                    valueRaw: "high"
                )
            ]
        )
    }

    /// The store-time gate (previously Cursor-only) must accept an OpenCode selection for the
    /// selected OpenCode model: discovery + the explicit resolver + store now give one coherent
    /// answer about which providers may carry model parameters.
    func testOpenCodeSelectionForSelectedModelIsAcceptedAndStored() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "OpenCode parameter store", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .openCode
        session.selectedModelRaw = "ollama-cloud/kimi-k3"

        let openCodeSelection = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "ollama-cloud/kimi-k3",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        try viewModel.mcpApplyModelParameterSelections(tabID: tabID, selections: [openCodeSelection])

        XCTAssertEqual(session.acpModelParameterSelections, [openCodeSelection])
    }

    /// The widened gate still rejects the mismatches it exists to catch: a selection whose
    /// provider differs from the selected agent, or whose base model differs from the selected
    /// model, is never stored. Non-ACP agents remain rejected outright.
    func testOpenCodeSelectionProviderAndModelMismatchesAreRejected() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "OpenCode parameter store rejects", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .openCode
        session.selectedModelRaw = "ollama-cloud/kimi-k3"

        // Provider mismatch: a Cursor selection on an OpenCode session is rejected.
        XCTAssertThrowsError(
            try viewModel.mcpApplyModelParameterSelections(
                tabID: tabID,
                selections: [selection(value: "high")]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("base model"))
        }
        XCTAssertTrue(session.acpModelParameterSelections.isEmpty)

        // Model mismatch: an OpenCode selection for ANOTHER OpenCode model is rejected too.
        XCTAssertThrowsError(
            try viewModel.mcpApplyModelParameterSelections(
                tabID: tabID,
                selections: [
                    ACPModelParameterSelection(
                        providerID: .openCode,
                        baseModelRaw: "anthropic/claude-sonnet",
                        kind: .thinking,
                        configID: "effort",
                        valueRaw: "high"
                    )
                ]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("base model"))
        }
        XCTAssertTrue(session.acpModelParameterSelections.isEmpty)

        // Non-ACP agent: rejected outright, with wording naming the actual provider.
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-5"
        XCTAssertThrowsError(
            try viewModel.mcpApplyModelParameterSelections(
                tabID: tabID,
                selections: [
                    ACPModelParameterSelection(
                        providerID: .openCode,
                        baseModelRaw: "ollama-cloud/kimi-k3",
                        kind: .thinking,
                        configID: "effort",
                        valueRaw: "high"
                    )
                ]
            )
        ) { error in
            XCTAssertTrue(String(describing: error).contains("ACP providers"))
            XCTAssertTrue(String(describing: error).contains(AgentProviderKind.codexExec.displayName))
        }
        XCTAssertTrue(session.acpModelParameterSelections.isEmpty)
    }

    /// A failed OpenCode parameter acquisition on a target-creating path must discard the
    /// target it allocated, not leave it outstanding. The injected provider throws mid-setup,
    /// AFTER the target exists: asserting the provider ran and the error is the injected one
    /// proves the throw came from acquisition (not a pre-allocation rejection, which would also
    /// leave the count at zero without exercising the discard scope).
    func testCreateDiscardsTargetWhenParameterAcquisitionFails() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "OpenCode create discard", root: fixture.root)
        let viewModel = window.agentModeViewModel
        // OpenCode must be available for its compound model_id to resolve; the default
        // availability context has it unavailable.
        window.apiSettingsViewModel.isOpenCodeConnected = true
        // Seed the OpenCode catalog so `model_id` validation resolves an OpenCode model rather
        // than rejecting it before the target is allocated.
        registerOpenCodeModel()
        actor AcquisitionProbe {
            var providerRuns = 0
            var allocations = 0

            func recordProviderRun() {
                providerRuns += 1
            }

            func recordAllocation() {
                allocations += 1
            }
        }
        let acquisitionProbe = AcquisitionProbe()
        let provider: AgentMCPModelParameterSupport.OneShotObservationProvider = { _, _, _ in
            await acquisitionProbe.recordProviderRun()
            throw MCPError.invalidParams("simulated OpenCode acquisition failure")
        }
        var service = makeManageService(
            window: window,
            openCodeOneShotObservationProvider: provider
        )
        // PROOF that a target was allocated before the acquisition threw: this hook fires only
        // after `mcpResolveOrCreateSessionTarget` creates the provisional target, so observing
        // it here decouples "allocated" from the trivially-true "count is zero after cleanup".
        service.testAfterTargetResolution = { _ in
            await acquisitionProbe.recordAllocation()
        }
        do {
            _ = try await service.execute(args: [
                "op": .string("create_session"),
                "model_id": .string(AgentModelSelectionID(
                    agentRaw: AgentProviderKind.openCode.rawValue,
                    modelRaw: "ollama-cloud/kimi-k3"
                ).rawValue),
                "model_parameters": .array([
                    .object(["config_id": .string("effort"), "value": .string("high")])
                ])
            ])
            XCTFail("create_session should have thrown")
        } catch {
            // The throw is the INJECTED acquisition error (so the failure came from parameter
            // acquisition, not a pre-allocation rejection)...
            XCTAssertTrue(
                error.localizedDescription.contains("simulated OpenCode acquisition failure"),
                "Expected the injected acquisition error, got \(error)"
            )
            // ...the provider actually ran for this request...
            let runs = await acquisitionProbe.providerRuns
            XCTAssertEqual(runs, 1, "The injected provider must have run for this create")
            // ...and a target WAS allocated (the hook fired) before the throw...
            let allocations = await acquisitionProbe.allocations
            XCTAssertEqual(allocations, 1, "A provisional target must have been allocated before acquisition")
            // ...and then discarded by the scope (not a rejection before allocation, which
            // likewise leaves zero but proves nothing about cleanup).
            XCTAssertEqual(viewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)
        }
    }

    func testResumeRejectsModelParameterChangesWhileRunIsActive() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor active resume", root: fixture.root)

        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID)
        let sessionID = UUID()
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .cursor
        session.selectedModelRaw = "grok-4.6"
        XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            compareAndSetInWorkspaceID: workspace.id
        ))
        session.runState = .running

        let service = makeManageService(window: window)
        do {
            _ = try await service.execute(args: [
                "op": .string("resume_session"),
                "session_id": .string(sessionID.uuidString),
                "model_parameters": .array([
                    .object([
                        "config_id": .string("effort"),
                        "value": .string("high")
                    ])
                ])
            ])
            XCTFail("Expected active resume configuration to be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("actively running"))
        }
        XCTAssertTrue(session.acpModelParameterSelections.isEmpty)
    }

    func testParameterWriteRejectsSessionThatBecameActiveAfterSetup() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor late admission", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .cursor
        session.selectedModelRaw = "grok-4.6"
        try viewModel.mcpApplyModelParameterSelections(tabID: tabID, selections: [selection(value: "low")])

        // Setup admitted an idle session; a run starts before the final write.
        session.runState = .running
        do {
            try viewModel.mcpApplyModelParameterSelections(tabID: tabID, selections: [selection(value: "high")])
            XCTFail("The final write must recheck run activity")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("actively running"))
        }
        XCTAssertEqual(session.acpModelParameterSelections.map(\.valueRaw), ["low"])
    }

    func testConfigurationRejectsRunActivatedDuringHydrationBeforeChangingModelOrParameters() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor configuration admission", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .cursor
        session.selectedModelRaw = "grok-4.6"
        try viewModel.mcpApplyModelParameterSelections(tabID: tabID, selections: [selection(value: "low")])
        session.hasLoadedPersistedState = false
        session.persistedLoadTask = Task { @MainActor in
            session.hasLoadedPersistedState = true
            session.runState = .running
        }
        defer { session.persistedLoadTask = nil }
        do {
            try await viewModel.mcpConfigureSession(
                tabID: tabID, agentRaw: AgentProviderKind.cursor.rawValue,
                modelRaw: "composer-2.5", reasoningEffortRaw: nil,
                modelParameterSelections: [.init(
                    providerID: .cursor, baseModelRaw: "composer-2.5", kind: .speed,
                    configID: "fast", valueRaw: "true"
                )],
                requireInactiveRunState: true
            )
            XCTFail("Configuration must recheck activity after hydration")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("actively running"))
        }
        XCTAssertEqual(session.runState, .running)
        XCTAssertEqual(session.selectedModelRaw, "grok-4.6")
        XCTAssertEqual(session.acpModelParameterSelections.map(\.valueRaw), ["low"])
    }

    func testExplicitResumeRejectsCompetingRunBeforeAndAfterActivationAndPreservesControl() async throws {
        for afterActivation in [false, true] {
            let fixture = try makeFixture()
            let window = try await makeWindow(name: "Cursor resume barrier", root: fixture.root)
            let viewModel = window.agentModeViewModel
            var service = makeManageService(window: window)
            let created = try await service.execute(args: [
                "op": .string("create_session"), "model_id": .string(cursorModelID),
                "model_parameters": request([("effort", "high"), ("fast", "false")])
            ])
            let sessionID = try XCTUnwrap(created.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: sessionID, createIfNeeded: false, sessionName: nil
            )
            let session = try XCTUnwrap(viewModel.session(for: target.tabID, createIfNeeded: false))
            await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            let reached = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            service.test_resumeSetupBoundary = { boundary in
                guard boundary == afterActivation else { return }
                reached.continuation.yield(())
                for await _ in release.stream {
                    break
                }
            }
            let barrierService = service
            let resume = Task { @MainActor in
                try await barrierService.execute(args: [
                    "op": .string("resume_session"), "session_id": .string(sessionID.uuidString),
                    "model_parameters": request([("effort", "low")])
                ])
            }
            for await _ in reached.stream {
                break
            }
            if !afterActivation {
                try await viewModel.mcpActivateControlContext(
                    forTabID: target.tabID, sessionID: sessionID, originatingConnectionID: UUID()
                )
            }
            let competingControl = try XCTUnwrap(session.mcpControlContext?.activationID)
            let capturedSelections = session.acpModelParameterSelections
            session.runState = .running
            release.continuation.yield(())
            do {
                _ = try await resume.value
                XCTFail("Explicit resume must lose to the competing run")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("active") || error.localizedDescription.contains("running"))
            }
            XCTAssertTrue(viewModel.session(for: target.tabID, createIfNeeded: false) === session)
            XCTAssertEqual(session.runState, .running)
            XCTAssertEqual(session.acpModelParameterSelections, capturedSelections)
            XCTAssertEqual(session.selectedModelRaw, "grok-4.6")
            XCTAssertEqual(session.mcpControlContext?.activationID, competingControl)

            service.test_resumeSetupBoundary = nil
            _ = try await service.execute(args: [
                "op": .string("resume_session"), "session_id": .string(sessionID.uuidString)
            ])
            XCTAssertEqual(session.mcpControlContext?.activationID, competingControl)
            XCTAssertEqual(session.acpModelParameterSelections, capturedSelections)
        }
    }

    func testResumeFailureSettlesProvisionalClaimAfterPublicSteerStartsNewerRun() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor resume public ownership", root: fixture.root)

        let viewModel = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let sessionID = UUID()
        viewModel.upsertSessionIndex(
            sessionID: sessionID,
            tabID: UUID(),
            name: "Cursor public ownership",
            lastUserMessageAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000),
            lastRunStateRaw: AgentSessionRunState.completed.rawValue,
            itemCount: 1,
            agentKindRaw: AgentProviderKind.cursor.rawValue,
            agentModelRaw: "grok-4.6",
            agentReasoningEffortRaw: nil,
            autoEditEnabled: false
        )

        let activationReached = expectation(description: "Resume published MCP control")
        let releaseActivation = AsyncStream<Void>.makeStream()
        var activatedSession: AgentModeViewModel.TabSession?
        viewModel.test_afterMCPControlActivation = { session in
            activatedSession = session
            activationReached.fulfill()
            for await _ in releaseActivation.stream {
                break
            }
        }
        defer {
            releaseActivation.continuation.yield(())
            viewModel.test_afterMCPControlActivation = nil
        }

        let resumeService = makeManageService(window: window)
        let resume = Task { @MainActor in
            try await resumeService.execute(args: [
                "op": .string("resume_session"),
                "session_id": .string(sessionID.uuidString),
                "model_id": .string(cursorModelID),
                "model_parameters": request([("effort", "high")])
            ])
        }
        defer { resume.cancel() }
        await fulfillment(of: [activationReached], timeout: 5)

        let session = try XCTUnwrap(activatedSession)
        XCTAssertEqual(session.activeAgentSessionID, sessionID)
        var steerService = makeRunService(window: window)
        steerService.testDispatchSteerInstruction = { dispatchedSessionID, _, _, agentModeVM in
            XCTAssertEqual(dispatchedSessionID, sessionID)
            let controlledSession = try XCTUnwrap(agentModeVM.mcpControlledSession(sessionID: dispatchedSessionID))
            XCTAssertTrue(controlledSession.mcpFollowUpRunPending)
            controlledSession.runState = .running
            agentModeVM.publishMCPStateChange(for: controlledSession)
            return .startedRun
        }
        _ = try await steerService.execute(args: [
            "op": .string("steer"),
            "session_id": .string(sessionID.uuidString),
            "message": .string("start the newer public run")
        ])
        XCTAssertTrue(session.runState.isActive)
        XCTAssertNotNil(session.mcpControlContext)

        releaseActivation.continuation.yield(())
        do {
            _ = try await resume.value
            XCTFail("The older resume must lose to the public steer run")
        } catch {
            XCTAssertTrue(String(describing: error).contains("actively running"), String(describing: error))
        }

        let settledTarget = try await viewModel.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: sessionID,
            createIfNeeded: true,
            sessionName: nil,
            expectedWorkspaceID: workspace.id
        )
        XCTAssertEqual(settledTarget.origin, .existingSession)
        viewModel.mcpAcceptSessionTarget(settledTarget)
        XCTAssertTrue(session.runState.isActive)
        XCTAssertNotNil(session.mcpControlContext)

        session.runState = .completed
        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
    }

    func testConfigurationRejectsStaleTargetBeforeChangingReplacementSession() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor stale target", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let original = await viewModel.ensureSessionReady(tabID: tabID)
        let expected = original.persistentBindingTransitionToken()
        let replacement = AgentModeViewModel.TabSession(tabID: tabID)
        replacement.hasLoadedPersistedState = true
        replacement.selectedAgent = .cursor
        replacement.selectedModelRaw = "grok-4.6"
        viewModel.test_installLiveSession(replacement)
        do {
            try await viewModel.mcpConfigureSession(
                tabID: tabID, agentRaw: AgentProviderKind.cursor.rawValue,
                modelRaw: "composer-2.5", reasoningEffortRaw: nil,
                requireInactiveRunState: true, expectedTarget: expected
            )
            XCTFail("A stale target cannot configure its replacement")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("binding changed"))
        }
        XCTAssertEqual(replacement.selectedModelRaw, "grok-4.6")
        XCTAssertTrue(replacement.acpModelParameterSelections.isEmpty)
    }

    func testLosingResumePreservesNewerInactiveActivationOnSameBinding() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor activation ownership", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let service = makeManageService(window: window)
        let created = try await service.execute(args: [
            "op": .string("create_session"), "model_id": .string(cursorModelID),
            "model_parameters": request([("effort", "high")])
        ])
        let sessionID = try XCTUnwrap(created.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let target = try await viewModel.mcpResolveOrCreateSessionTarget(
            tabID: nil, sessionID: sessionID, createIfNeeded: false, sessionName: nil
        )
        let session = try XCTUnwrap(viewModel.session(for: target.tabID, createIfNeeded: false))
        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        let reached = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var holdFirstActivation = true
        viewModel.test_afterMCPControlRegistration = { _ in
            guard holdFirstActivation else { return }
            holdFirstActivation = false
            reached.continuation.yield(())
            for await _ in release.stream {
                break
            }
        }
        defer { viewModel.test_afterMCPControlRegistration = nil }
        let losingResume = Task { @MainActor in
            try await service.execute(args: [
                "op": .string("resume_session"), "session_id": .string(sessionID.uuidString),
                "model_parameters": request([("effort", "low")])
            ])
        }
        for await _ in reached.stream {
            break
        }
        _ = try await service.execute(args: [
            "op": .string("resume_session"), "session_id": .string(sessionID.uuidString),
            "model_parameters": request([("effort", "medium")])
        ])
        let winningContext = try XCTUnwrap(session.mcpControlContext)
        XCTAssertFalse(session.runState.isActive)
        release.continuation.yield(())
        do {
            _ = try await losingResume.value
            XCTFail("Superseded activation must reject its older resume")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("control activation"))
        }
        XCTAssertTrue(viewModel.session(for: target.tabID, createIfNeeded: false) === session)
        XCTAssertFalse(session.runState.isActive)
        XCTAssertEqual(session.mcpControlContext?.activationID, winningContext.activationID)
        XCTAssertEqual(session.mcpControlContext?.registration, winningContext.registration)
        XCTAssertEqual(session.acpModelParameterSelections.map(\.valueRaw), ["medium"])
    }

    func testOwnedDeactivationCannotRemoveSuccessorActivation() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor owned cleanup", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let target = try await viewModel.mcpResolveOrCreateSessionTarget(
            tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: nil
        )
        let sessionID = try XCTUnwrap(target.sessionID)
        let oldContext = try await viewModel.mcpActivateControlContext(
            forTabID: target.tabID, sessionID: sessionID, originatingConnectionID: UUID()
        )
        let successor = try await viewModel.mcpActivateControlContext(
            forTabID: target.tabID, sessionID: sessionID, originatingConnectionID: UUID()
        )
        let didRemove = await viewModel.mcpDeactivateOwnedControlContext(
            sessionID: sessionID, expectedContext: oldContext
        )
        XCTAssertFalse(didRemove)
        let session = try XCTUnwrap(viewModel.session(for: target.tabID, createIfNeeded: false))
        XCTAssertEqual(session.mcpControlContext?.activationID, successor.activationID)
        XCTAssertEqual(session.mcpControlContext?.registration, successor.registration)
        let removedOwnedSuccessor = await viewModel.mcpDeactivateOwnedControlContext(
            sessionID: sessionID, expectedContext: successor
        )
        XCTAssertTrue(removedOwnedSuccessor)
        XCTAssertNil(session.mcpControlContext)
    }

    func testAgentManageListCreateAndResumeUseReleaseCatalogMetadata() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP", root: fixture.root)

        let service = makeManageService(window: window)
        let listed = try await service.execute(args: ["op": .string("list_agents")])
        XCTAssertEqual(
            listedParameterConfigIDs(listed, modelRaw: "grok-4.6"),
            ["effort", "fast"]
        )

        let modelID = cursorModelID
        let created = try await service.execute(args: [
            "op": .string("create_session"),
            "model_id": .string(modelID),
            "model_parameters": request([
                ("effort", "high"),
                ("fast", "true")
            ])
        ])
        XCTAssertEqual(effectiveParameterConfigIDs(created), ["effort", "fast"])
        let createdParameters = try XCTUnwrap(created.objectValue?["agent"]?.objectValue?["model_parameters"]?.arrayValue)
        XCTAssertEqual(createdParameters.compactMap { $0.objectValue?["value"]?.stringValue }, ["high", "true"])
        XCTAssertEqual(createdParameters.compactMap { $0.objectValue?["base_model"]?.stringValue }, ["grok-4.6", "grok-4.6"])
        let sessionID = try XCTUnwrap(created.objectValue?["session_id"]?.stringValue)

        let resumed = try await service.execute(args: [
            "op": .string("resume_session"),
            "session_id": .string(sessionID),
            "model_id": .string(modelID),
            "model_parameters": request([
                ("effort", "low"),
                ("fast", "false")
            ])
        ])
        XCTAssertEqual(effectiveParameterConfigIDs(resumed), ["effort", "fast"])
        let resumedParameters = try XCTUnwrap(resumed.objectValue?["agent"]?.objectValue?["model_parameters"]?.arrayValue)
        XCTAssertEqual(resumedParameters.compactMap { $0.objectValue?["value"]?.stringValue }, ["low", "false"])
        XCTAssertEqual(resumedParameters.compactMap { $0.objectValue?["base_model"]?.stringValue }, ["grok-4.6", "grok-4.6"])
    }

    func testAgentManageListAgentsRefreshesOpenCodeCatalogForActiveWorkspaceBeforeEnrichment() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "OpenCode workspace catalog", root: fixture.root)
        window.apiSettingsViewModel.isOpenCodeConnected = true

        let staleModel = "opencode-go/glm-5.3"
        let activeWorkspaceModel = "deepseek/deepseek-flash"
        let options: [AgentModelOption] = [
            AgentModelOption(
                rawValue: staleModel,
                displayName: "GLM 5.3",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: true
            ),
            AgentModelOption(
                rawValue: activeWorkspaceModel,
                displayName: "DeepSeek Flash",
                description: nil,
                isPlaceholderDefault: false,
                isProviderDefault: false
            )
        ]
        AgentACPModelRegistry.shared.test_reset(providerID: .openCode)
        defer { AgentACPModelRegistry.shared.test_reset(providerID: .openCode) }
        _ = AgentACPModelRegistry.shared.updateDiscoveredModels(
            ACPDiscoveredSessionModels(
                options: options,
                currentModelRaw: staleModel,
                modelParameterSets: []
            ),
            for: .openCode
        )

        actor AcquisitionCapture {
            var catalogWorkspaces: [String?] = []
            var parameterRequests: [(String?, String)] = []

            func recordCatalog(workspace: String?) {
                catalogWorkspaces.append(workspace)
            }

            func recordParameter(workspace: String?, model: String) {
                parameterRequests.append((workspace, model))
            }

            func recordedCatalogWorkspaces() -> [String?] {
                catalogWorkspaces
            }

            func recordedParameterRequests() -> [(String?, String)] {
                parameterRequests
            }
        }
        let capture = AcquisitionCapture()
        let freshCatalog = ACPDiscoveredSessionModels(
            options: options,
            currentModelRaw: activeWorkspaceModel,
            modelParameterSets: []
        )
        let service = makeManageService(
            window: window,
            openCodeOneShotObservationProvider: { workspacePath, modelRaw, _ in
                await capture.recordParameter(workspace: workspacePath, model: modelRaw)
                return OpenCodeACPModelParameterSnapshot(
                    key: OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw),
                    state: .available(ACPModelParameterSet(
                        baseModelRaw: modelRaw,
                        parameters: [
                            .init(
                                kind: .thinking,
                                configID: "effort",
                                displayName: "Effort",
                                choices: [
                                    .init(rawValue: "low", displayName: "Low"),
                                    .init(rawValue: "high", displayName: "High")
                                ],
                                currentValueRaw: "low"
                            )
                        ]
                    )),
                    updatedAt: Date()
                )
            },
            openCodeCatalogSnapshotProvider: { workspacePath in
                await capture.recordCatalog(workspace: workspacePath)
                return OpenCodeACPModelPollingService.Snapshot(
                    models: freshCatalog,
                    fetchedAt: Date(),
                    isLiveDiscovery: true
                )
            }
        )

        let listed = try await service.execute(args: ["op": .string("list_agents")])
        let expectedWorkspace = fixture.root.standardizedFileURL.path
        let catalogWorkspaces = await capture.recordedCatalogWorkspaces()
        XCTAssertEqual(catalogWorkspaces.compactMap(\.self), [expectedWorkspace])
        let parameterRequests = await capture.recordedParameterRequests()
        XCTAssertEqual(parameterRequests.map(\.0), [expectedWorkspace])
        XCTAssertEqual(parameterRequests.map(\.1), [activeWorkspaceModel])
        XCTAssertEqual(
            listedParameterConfigIDs(listed, agent: .openCode, modelRaw: activeWorkspaceModel),
            ["effort"]
        )
        XCTAssertTrue(listedParameterConfigIDs(listed, agent: .openCode, modelRaw: staleModel).isEmpty)
    }

    /// OpenCode's choices can differ between checkouts, so a start can be refused after it created a worktree. The
    /// refusal then names what was kept, and suggests `worktree_id` only in a workspace where a start can use it. A
    /// worktree that existed before isn't named.
    func testOpenCodeRefusalNamesOnlyTheWorktreeThatTheStartCreated() async throws {
        for folder in [nil, "app"] {
            let fixture = try await makeOpenCodeWorktreeFixture(workspaceFolder: folder)
            var dispatched: [[String]] = []
            var service = makeRunService(window: fixture.window, successfulStart: true, observeSuccessfulStart: {
                dispatched.append($0.map(\.valueRaw))
            })
            service.openCodeOneShotObservationProvider = { path, model, _ in
                Self.openCodeSnapshot(offersHigh: path.map(Self.resolved) == fixture.agentFolder, path: path, model: model)
            }
            let reason = "Unknown value 'low' for model parameter 'effort'. Allowed values: high."

            let message = try await refusal(by: service, fixture.start(effort: "low", fixture.newWorktree))
            let worktrees = try await VCSService.shared.listGitWorktrees(at: fixture.repository)
            let created = try XCTUnwrap(worktrees.first { Self.resolved($0.path) == fixture.checkout.path })
            let branch = try fixture.git.runGit(["branch", "--show-current"], at: fixture.checkout)
            XCTAssertTrue(message.hasPrefix("\(reason)\n"), message)
            for line in ["path: \(created.path)\n", "branch: \(branch)", "worktree_id: \(created.worktreeID)\n"] {
                XCTAssertTrue(message.contains("\n\(line)"), message)
            }
            XCTAssertEqual(message.contains("pass worktree_id instead of worktree_create"), folder == nil, message)
            XCTAssertFalse(message.contains("The tab of this start may still use them"), message)
            XCTAssertEqual(fixture.window.agentModeViewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)

            let existing: [String: Value] = ["worktree_id": .string(created.worktreeID)]
            let secondRefusal = try await refusal(by: service, fixture.start(effort: "low", existing))
            XCTAssertTrue(dispatched.isEmpty)
            guard folder == nil else {
                XCTAssertTrue(secondRefusal.hasPrefix("worktree path must be inside a loaded root"), secondRefusal)
                XCTAssertTrue(message.contains("\nA start can't reuse them by worktree_id: \(secondRefusal)\n"), message)
                continue
            }
            XCTAssertEqual(secondRefusal, reason)
            _ = try await service.execute(args: fixture.start(effort: "high", existing))
            XCTAssertEqual(dispatched, [["high"]])
        }
    }

    /// The choices that OpenCode offers in one folder say nothing about another one, or about a tab that is gone.
    func testStartIsRefusedIfItsTargetChangesWhileOpenCodeIsAsked() async throws {
        let changes: [(reason: String, change: @MainActor (WindowState, UUID) -> Void)] = [
            ("The new agent's working folder changed", { $0.agentModeViewModel.session(for: $1).worktreeBindings = [] }),
            ("The Agent session target is no longer owned", { window, tabID in
                for index in window.workspaceManager.workspaces.indices {
                    window.workspaceManager.workspaces[index].composeTabs.removeAll { $0.id == tabID }
                }
            })
        ]
        for (reason, change) in changes {
            let fixture = try await makeOpenCodeWorktreeFixture()
            var service = makeRunService(window: fixture.window, successfulStart: true, observeSuccessfulStart: { _ in
                XCTFail("\(reason): the start was sent")
            })
            var tabID: UUID?
            service.testAfterTargetResolution = { tabID = $0.tabID }
            service.openCodeOneShotObservationProvider = { path, model, _ in
                try await change(fixture.window, XCTUnwrap(tabID))
                return Self.openCodeSnapshot(offersHigh: true, path: path, model: model)
            }

            let message = try await refusal(by: service, fixture.start(effort: "high", fixture.newWorktree))
            XCTAssertTrue(message.hasPrefix(reason), message)
            XCTAssertTrue(message.contains("/new checkout\n"), message)
        }
    }

    /// An observation also ends with a cancellation when OpenCode's polling service shuts down. A refused start can be
    /// cancelled too, while it checks whether another start can reuse the worktree.
    func testCancelledStartStaysACancellationAfterItCreatedAWorktree() async throws {
        for endsInObservation in [true, false] {
            let fixture = try await makeOpenCodeWorktreeFixture()
            var service = makeRunService(window: fixture.window, successfulStart: true)
            service.openCodeOneShotObservationProvider = { path, model, _ in
                if endsInObservation {
                    throw CancellationError()
                }
                return Self.openCodeSnapshot(offersHigh: true, path: path, model: model)
            }
            let checksForReuse = endsInObservation ? nil : expectation(description: "The refused start checks for reuse")
            if let checksForReuse {
                service.gitTargetResolver = GitRepoTargetResolver(dependencies: .init(
                    resolveRepo: GitRepoTargetResolver.Dependencies.live.resolveRepo,
                    listWorktrees: { _ in
                        checksForReuse.fulfill()
                        try await Task.sleep(for: .seconds(60))
                        return []
                    }
                ))
            }
            let worktree = fixture.newWorktree.merging(["worktree_branch": "feature/kept"]) { $1 }
            let start = Task { [service] in
                try await service.execute(args: fixture.start(effort: "low", worktree))
            }
            if let checksForReuse {
                await fulfillment(of: [checksForReuse], timeout: 20)
                start.cancel()
            }

            guard case let .failure(error) = await start.result else { return XCTFail("The start was accepted") }
            XCTAssertTrue(error is CancellationError, "Ends in the observation: \(endsInObservation), \(error)")
            XCTAssertEqual(fixture.window.agentModeViewModel.test_outstandingProvisionalMCPSessionTargetCount, 0)
            XCTAssertEqual(try fixture.git.runGit(["branch", "--show-current"], at: fixture.checkout), "feature/kept\n")
        }
    }

    /// A tab that existed before the start stays open with the new worktree, which its session would lose if the caller
    /// followed the advice to remove it.
    func testRefusalSaysThatAnExistingTabUsesTheNewWorktree() async throws {
        let fixture = try await makeOpenCodeWorktreeFixture()
        let viewModel = fixture.window.agentModeViewModel
        let tabID = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let existing = try await viewModel.mcpResolveOrCreateSessionTarget(
            tabID: tabID, sessionID: nil, createIfNeeded: true, sessionName: nil
        )
        viewModel.mcpAcceptSessionTarget(existing)
        var service = makeRunService(window: fixture.window, targetTabID: tabID)
        service.openCodeOneShotObservationProvider = { path, model, _ in
            Self.openCodeSnapshot(offersHigh: true, path: path, model: model)
        }

        let message = try await refusal(by: service, fixture.start(effort: "low", fixture.newWorktree))
        let folder = try viewModel.effectiveWorkspacePath(for: viewModel.session(for: tabID))
        XCTAssertEqual(folder.map(Self.resolved), fixture.agentFolder)
        XCTAssertTrue(message.contains("The tab of this start may still use them"), message)
    }

    func testAgentRunStartRejectsUnknownReleaseCatalogParameter() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Run", root: fixture.root)
        let service = makeRunService(window: window)

        do {
            _ = try await service.execute(args: [
                "op": .string("start"),
                "message": .string("Reject stale metadata."),
                "model_id": .string(cursorModelID),
                "model_parameters": request([("workspace_effort", "high")])
            ])
            XCTFail("Expected stale parameter metadata to be rejected")
        } catch {
            XCTAssertTrue(String(describing: error).contains("workspace_effort"))
        }
    }

    func testAgentRunSuccessfulStartStagesLegacyComposerAliasWithCanonicalSpeedSelection() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Successful Run", root: fixture.root)
        var stagedSelections: [ACPModelParameterSelection] = []
        let service = makeRunService(
            window: window,
            successfulStart: true,
            observeSuccessfulStart: { selections in
                stagedSelections = selections
            }
        )

        _ = try await service.execute(args: [
            "op": .string("start"),
            "message": .string("Use the configured Cursor speed."),
            "model_id": .string(AgentModelSelectionID(
                agentRaw: AgentProviderKind.cursor.rawValue,
                modelRaw: "composer-2"
            ).rawValue),
            "model_parameters": request([("fast", "true")]),
            "detach": .bool(true)
        ])

        XCTAssertEqual(stagedSelections.map(\.baseModelRaw), ["composer-2.5"])
        XCTAssertEqual(stagedSelections.map(\.configID), ["fast"])
        XCTAssertEqual(stagedSelections.map(\.valueRaw), ["true"])
    }

    func testAgentRunFailedStartRestoresExistingSessionCursorParameters() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Run Rollback", root: fixture.root)
        let agentModeVM = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: tabID,
            sessionID: nil,
            createIfNeeded: true,
            sessionName: nil
        )
        let sessionID = try XCTUnwrap(target.sessionID)
        agentModeVM.mcpAcceptSessionTarget(target)
        _ = try await agentModeVM.mcpStageModelParameterSelections(
            tabID: tabID,
            agentRaw: AgentProviderKind.cursor.rawValue,
            modelRaw: "grok-4.6",
            selections: [selection(value: "low")]
        )

        var stagedValueAtFailure: String?
        let service = makeRunService(
            window: window,
            targetTabID: tabID,
            beforeStartFailure: { viewModel, targetTabID in
                stagedValueAtFailure = viewModel.session(for: targetTabID)
                    .acpModelParameterSelections.first?.valueRaw
            }
        )

        do {
            _ = try await service.execute(args: [
                "op": .string("start"),
                "message": .string("Fail after staging Cursor parameters."),
                "model_id": .string(cursorModelID),
                "model_parameters": request([("effort", "high")])
            ])
            XCTFail("Expected the injected provider start failure")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Injected provider start failure"))
        }

        let retainedSession = agentModeVM.session(for: tabID)
        XCTAssertEqual(stagedValueAtFailure, "high")
        XCTAssertEqual(retainedSession.activeAgentSessionID, sessionID)
        XCTAssertEqual(retainedSession.acpModelParameterSelections.first?.valueRaw, "low")
    }

    func testRollbackRestoresOnlyParametersWithoutNewerIntent() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor independent parameter rollback", root: fixture.root)
        let viewModel = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let session = await viewModel.ensureSessionReady(tabID: tabID)
        session.selectedAgent = .cursor
        session.selectedModelRaw = "grok-4.6"
        let speed: (String) -> ACPModelParameterSelection = { value in
            .init(providerID: .cursor, baseModelRaw: "grok-4.6", kind: .speed, configID: "fast", valueRaw: value)
        }
        try viewModel.mcpApplyModelParameterSelections(
            tabID: tabID, selections: [selection(value: "low"), speed("false")]
        )
        let rollback = try XCTUnwrap(viewModel.mcpStageModelParameterSelections(
            tabID: tabID, agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: "grok-4.6",
            selections: [selection(value: "high"), speed("true")]
        ))
        // The newer intent adopts the staged Speed value, leaving Effort owned by the old start.
        try viewModel.mcpApplyModelParameterSelections(tabID: tabID, selections: [speed("true")])
        viewModel.mcpRollbackStagedModelParameterSelections(rollback)
        XCTAssertEqual(session.acpModelParameterSelections.first { $0.kind == .thinking }?.valueRaw, "low")
        XCTAssertEqual(session.acpModelParameterSelections.first { $0.kind == .speed }?.valueRaw, "true")
    }

    func testAgentRunFailedStartPreservesNewerCursorParameterSelection() async throws {
        try await assertFailedStartPreservesNewerSelection("medium")
        try await assertFailedStartPreservesNewerSelection("high")
    }

    // MARK: - Distribution role-pin inheritance (issue #81, plan §8.5 entry points)

    /// A task-label `model_id` inherits the role's stored pin as the staged baseline through a
    /// real `agent_run` start, and explicit `model_parameters` override the inherited identity
    /// (last-wins per identity). The resolver's DEBUG store seam supplies the isolated role
    /// bucket; production resolution reads `GlobalSettingsStore.shared`, which tests must not
    /// write (it persists to the user's real settings file).
    func testAgentRunStartRoleLabelInheritsStoredPinAndExplicitOverrides() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Role Inherit", root: fixture.root)
        AgentMCPSelectionResolver.testRoleDefaultsStore = roleDefaultsStore(
            engineerValueRaw: "high",
            exploreValueRaw: "low"
        )
        defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }

        var stagedWithoutExplicit: [ACPModelParameterSelection] = []
        var inheritedAgentRaw: String?
        var inheritedModelRaw: String?
        let inheritService = makeRunService(
            window: window,
            successfulStart: true,
            observeSuccessfulStart: { selections in
                stagedWithoutExplicit = selections
            },
            observeResolvedSelection: { agentRaw, modelRaw in
                inheritedAgentRaw = agentRaw
                inheritedModelRaw = modelRaw
            }
        )

        _ = try await inheritService.execute(args: [
            "op": .string("start"),
            "message": .string("Run with the engineer role's stored pin."),
            "model_id": .string("engineer"),
            "detach": .bool(true)
        ])

        XCTAssertEqual(inheritedAgentRaw, AgentProviderKind.cursor.rawValue)
        XCTAssertEqual(inheritedModelRaw, "grok-4.6")
        XCTAssertEqual(stagedWithoutExplicit, [selection(value: "high")])

        // The same role-label start with an explicit value replaces the inherited identity.
        var stagedWithExplicit: [ACPModelParameterSelection] = []
        let overrideService = makeRunService(
            window: window,
            successfulStart: true,
            observeSuccessfulStart: { selections in
                stagedWithExplicit = selections
            }
        )

        _ = try await overrideService.execute(args: [
            "op": .string("start"),
            "message": .string("Explicit effort overrides the inherited engineer pin."),
            "model_id": .string("engineer"),
            "model_parameters": request([("effort", "low")]),
            "detach": .bool(true)
        ])

        XCTAssertEqual(stagedWithExplicit, [selection(value: "low")])
    }

    /// A compound `model_id` inherits no role pin even while the same agent/model carries a
    /// stored role bucket: the resolver returns no baseline for compounds, so nothing is staged
    /// when the caller supplies no explicit parameters.
    func testAgentRunStartCompoundModelIDInheritsNoRolePin() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Compound No Inherit", root: fixture.root)
        AgentMCPSelectionResolver.testRoleDefaultsStore = roleDefaultsStore(
            engineerValueRaw: "high",
            exploreValueRaw: "low"
        )
        defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }

        var stagedSelections: [ACPModelParameterSelection] = [selection(value: "should-be-replaced")]
        let service = makeRunService(
            window: window,
            successfulStart: true,
            observeSuccessfulStart: { selections in
                stagedSelections = selections
            }
        )

        _ = try await service.execute(args: [
            "op": .string("start"),
            "message": .string("Compound selections start from a clean parameter baseline."),
            "model_id": .string(cursorModelID),
            "detach": .bool(true)
        ])

        XCTAssertTrue(stagedSelections.isEmpty)
    }

    /// `agent_explore` delivers the captured explore-role selections onto its fresh target before
    /// the run starts. The caller session is a real MCP-controlled non-explore session; the DEBUG
    /// store seam gives the explore role a distinct stored pin so the delivery is observable.
    func testAgentExploreStartDeliversCapturedExploreRoleSelections() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Explore Delivery", root: fixture.root)
        let agentModeVM = window.agentModeViewModel
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let callerTabID = try XCTUnwrap(workspace.activeComposeTabID)
        let callerSessionID = UUID()
        let callerSession = await agentModeVM.ensureSessionReady(tabID: callerTabID)
        // The persistent binding assigns the session's active ID (get-only otherwise), which
        // control-context activation requires.
        XCTAssertNotNil(agentModeVM.test_installPersistentSessionBinding(
            sessionID: callerSessionID,
            on: callerSession,
            compareAndSetInWorkspaceID: workspace.id
        ))
        _ = try await agentModeVM.mcpActivateControlContext(
            forTabID: callerTabID,
            sessionID: callerSessionID,
            originatingConnectionID: nil,
            taskLabelKind: .engineer,
            markSessionAsMCPOriginated: true
        )
        addTeardownBlock {
            await agentModeVM.mcpDeactivateControlContext(sessionID: callerSessionID, cleanupSessionStore: true)
        }
        AgentMCPSelectionResolver.testRoleDefaultsStore = roleDefaultsStore(
            engineerValueRaw: "high",
            exploreValueRaw: "low"
        )
        defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }

        var stagedSelections: [ACPModelParameterSelection] = [selection(value: "should-be-replaced")]
        var exploreTaskLabel: AgentModelCatalog.TaskLabelKind?
        let service = makeExploreService(
            window: window,
            sourceTabID: callerTabID,
            observeStagedSelections: { selections in
                stagedSelections = selections
            },
            observeTaskLabel: { exploreTaskLabel = $0 }
        )

        _ = try await service.execute(args: [
            "op": .string("start"),
            "message": .string("Explore with the stored explore pin."),
            "detach": .bool(true)
        ])

        XCTAssertEqual(exploreTaskLabel, .explore)
        // The staged baseline is the explore role's own pin, not the engineer caller's.
        XCTAssertEqual(stagedSelections, [selection(value: "low")])
    }

    /// Cursor effort and speed pinned through the Settings mutation path persist, reload, and
    /// both reach a role-label run, through workspace inheritance and a workspace override. An
    /// explicit one-kind value replaces only that kind, and a compound ID inherits neither pin.
    func testSettingsPinnedCursorEffortAndSpeedReachRoleLabelRun() async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(
            name: "Cursor MCP Settings Pins",
            root: fixture.root,
            isolatesProviderCatalogs: true
        )
        let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.id)
        let settingsURL = fixture.root.appendingPathComponent("Settings/globalSettings.json")
        let effort = selection(value: "xhigh")
        let speed = speedSelection(value: "false")

        let writer = try isolatedSettingsStore(fileURL: settingsURL)
        for pin in [effort, speed] {
            try writer.setAgentModelsRoleModelParameter(
                .set(pin),
                roleRawValue: AgentModelCatalog.TaskLabelKind.engineer.rawValue,
                displayedSelectionID: XCTUnwrap(AgentModelSelectionID.parse(cursorModelID)),
                scope: .global
            )
        }
        let reloaded = try isolatedSettingsStore(fileURL: settingsURL)
        XCTAssertEqual(reloaded.globalAgentModelsProfile().mcpAgentRoleModelParameters?["engineer"], [effort, speed])
        reloaded.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useGlobalSettings)
        AgentMCPSelectionResolver.testRoleDefaultsStore = reloaded
        defer { AgentMCPSelectionResolver.testRoleDefaultsStore = nil }

        func stagedSelections(_ args: [String: Value]) async throws -> [ACPModelParameterSelection] {
            var staged: [ACPModelParameterSelection] = [selection(value: "should-be-replaced")]
            let service = makeRunService(
                window: window,
                successfulStart: true,
                observeSuccessfulStart: { staged = $0 }
            )
            _ = try await service.execute(args: args.merging([
                "op": .string("start"),
                "message": .string("Run with Settings-pinned Cursor parameters."),
                "detach": .bool(true)
            ]) { explicit, _ in explicit })
            return staged
        }

        let inherited = try await stagedSelections(["model_id": .string("engineer")])
        XCTAssertEqual(Set(inherited), [effort, speed], "The inheriting workspace receives both global pins.")

        let explicitEffort = try await stagedSelections([
            "model_id": .string("engineer"),
            "model_parameters": request([("effort", "low")])
        ])
        XCTAssertEqual(Set(explicitEffort), [selection(value: "low"), speed], "An explicit effort keeps the speed pin.")

        let compound = try await stagedSelections(["model_id": .string(cursorModelID)])
        XCTAssertTrue(compound.isEmpty, "A compound model_id inherits no role pin.")

        reloaded.setWorkspaceAgentModelsInheritanceMode(workspaceID: workspaceID, mode: .useWorkspaceOverrides)
        let workspaceSpeed = speedSelection(value: "true")
        try reloaded.setAgentModelsRoleModelParameter(
            .set(workspaceSpeed),
            roleRawValue: AgentModelCatalog.TaskLabelKind.engineer.rawValue,
            displayedSelectionID: XCTUnwrap(AgentModelSelectionID.parse(cursorModelID)),
            scope: .workspace(workspaceID)
        )
        let overridden = try await stagedSelections(["model_id": .string("engineer")])
        XCTAssertEqual(Set(overridden), [effort, workspaceSpeed], "The workspace override keeps its copied effort.")
        XCTAssertEqual(
            reloaded.globalAgentModelsProfile().mcpAgentRoleModelParameters?["engineer"],
            [effort, speed],
            "A workspace edit leaves the global pins alone."
        )
    }

    private func isolatedSettingsStore(fileURL: URL) throws -> GlobalSettingsStore {
        let suiteName = "MCPWorkspaceScopedCursorModelParameterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
    }

    private func speedSelection(value: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .speed,
            configID: "fast",
            valueRaw: value
        )
    }

    /// Isolated role-defaults store for the resolver's DEBUG seam. The engineer and explore roles
    /// carry distinct stored pins over the same cursor model, so per-role bucket identity and
    /// canonical-model filtering are both exercised.
    private func roleDefaultsStore(
        engineerValueRaw: String,
        exploreValueRaw: String
    ) -> AgentModelsProfileRoleDefaultsStore {
        AgentModelsProfileRoleDefaultsStore(
            overrides: [
                AgentModelCatalog.TaskLabelKind.engineer.rawValue: cursorModelID,
                AgentModelCatalog.TaskLabelKind.explore.rawValue: cursorModelID
            ],
            roleModelParameters: [
                AgentModelCatalog.TaskLabelKind.engineer.rawValue: [selection(value: engineerValueRaw)],
                AgentModelCatalog.TaskLabelKind.explore.rawValue: [selection(value: exploreValueRaw)]
            ]
        )
    }

    private func assertFailedStartPreservesNewerSelection(_ newerValue: String) async throws {
        let fixture = try makeFixture()
        let window = try await makeWindow(name: "Cursor MCP Run Concurrent Selection", root: fixture.root)
        let agentModeVM = window.agentModeViewModel
        let tabID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.activeComposeTabID)
        let initialTarget = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: tabID,
            sessionID: nil,
            createIfNeeded: true,
            sessionName: nil
        )
        _ = try await agentModeVM.mcpStageModelParameterSelections(
            tabID: tabID,
            agentRaw: AgentProviderKind.cursor.rawValue,
            modelRaw: "grok-4.6",
            selections: [selection(value: "low")]
        )
        agentModeVM.mcpAcceptSessionTarget(initialTarget)

        let service = makeRunService(
            window: window,
            targetTabID: tabID,
            resumeValueBeforeStartFailure: newerValue
        )

        do {
            _ = try await service.execute(args: [
                "op": .string("start"),
                "message": .string("Preserve a newer parameter selection after failure."),
                "model_id": .string(cursorModelID),
                "model_parameters": request([("effort", "high")])
            ])
            XCTFail("Expected the injected provider start failure")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Injected provider start failure"))
        }

        XCTAssertEqual(
            agentModeVM.session(for: tabID).acpModelParameterSelections.first?.valueRaw,
            newerValue
        )
    }

    private func registerOpenCodeModel() {
        AgentACPModelRegistry.shared.test_reset(providerID: .openCode)
        addTeardownBlock { @MainActor in AgentACPModelRegistry.shared.test_reset(providerID: .openCode) }
        _ = AgentACPModelRegistry.shared.updateDiscoveredModels(
            ACPDiscoveredSessionModels(
                options: [
                    .init(
                        rawValue: "ollama-cloud/kimi-k3",
                        displayName: "Kimi K3",
                        description: nil,
                        isPlaceholderDefault: false,
                        isProviderDefault: true
                    )
                ],
                currentModelRaw: "ollama-cloud/kimi-k3",
                modelParameterSets: []
            ),
            for: .openCode
        )
    }

    /// A workspace whose only root is a repository or a folder inside it, and a place for a new worktree with a space in
    /// its path.
    private struct OpenCodeWorktreeFixture {
        let window: WindowState
        let git: ReviewGitRepositoryFixture
        let repository: URL
        let workspaceFolder: String?

        var checkout: URL {
            repository.deletingLastPathComponent().appendingPathComponent("new checkout")
        }

        var agentFolder: String {
            (workspaceFolder.map { checkout.appendingPathComponent($0) } ?? checkout).path
        }

        var newWorktree: [String: Value] {
            ["worktree_create": true, "worktree_path": .string(checkout.path), "allow_external_worktree_path": true]
        }

        func start(effort: String, _ worktree: [String: Value]) -> [String: Value] {
            worktree.merging([
                "op": "start",
                "message": "Check the worktree.",
                "detach": true,
                "model_id": "openCode:ollama-cloud/kimi-k3",
                "model_parameters": [["config_id": "effort", "value": .string(effort)]]
            ]) { $1 }
        }
    }

    private func makeOpenCodeWorktreeFixture(workspaceFolder: String? = nil) async throws -> OpenCodeWorktreeFixture {
        let git = try ReviewGitRepositoryFixture()
        addTeardownBlock { git.cleanup() }
        let repository = try git.makeRepository(named: "project", files: ["app/main.swift": "app"]).resolvingSymlinksInPath()
        let window = try await makeWindow(
            name: "OpenCode worktree start",
            root: workspaceFolder.map { repository.appendingPathComponent($0) } ?? repository,
            isolatesProviderCatalogs: true
        )
        window.apiSettingsViewModel.isOpenCodeConnected = true
        registerOpenCodeModel()
        return OpenCodeWorktreeFixture(window: window, git: git, repository: repository, workspaceFolder: workspaceFolder)
    }

    private nonisolated static func openCodeSnapshot(
        offersHigh: Bool, path: String?, model: String
    ) -> OpenCodeACPModelParameterSnapshot {
        let effort = ACPModelParameterTestSupport.definition(kind: .thinking, configID: "effort", values: ["high"])
        return OpenCodeACPModelParameterSnapshot(
            key: .init(workspacePath: path, modelRaw: model),
            state: offersHigh ? .available(.init(baseModelRaw: model, parameters: [effort])) : .noUsableParameters,
            updatedAt: Date()
        )
    }

    private nonisolated static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func refusal(by service: AgentRunMCPToolService, _ arguments: [String: Value]) async throws -> String {
        do {
            let reply = try await service.execute(args: arguments)
            throw MCPError.internalError("The start was accepted: \(reply)")
        } catch let MCPError.invalidParams(message?) {
            return message
        }
    }

    private var cursorModelID: String {
        AgentModelSelectionID(agentRaw: AgentProviderKind.cursor.rawValue, modelRaw: "grok-4.6").rawValue
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rpce-cursor-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = Fixture(root: root)
        addTeardownBlock { fixture.cleanup() }
        return fixture
    }

    /// `isolatesProviderCatalogs: true` builds the window through
    /// `ACPModelParameterTestSupport.makeWindowWithoutLiveProviderCatalogs()`.
    private func makeWindow(
        name: String,
        root: URL,
        isolatesProviderCatalogs: Bool = false
    ) async throws -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = isolatesProviderCatalogs
            ? ACPModelParameterTestSupport.makeWindowWithoutLiveProviderCatalogs()
            : WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            window.beginClose()
            // Closing suppresses UI root unloading, so stop fixture writers before root cleanup.
            await window.workspaceFilesViewModel.unloadAllRootFolders()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        try await MCPWindowTestSupport.waitForInitialization(of: window)
        // New workspaces have a normalized blank tab whose switch load needs Agent Mode active.
        window.agentModeViewModel.setAgentModeActive(true)
        window.apiSettingsViewModel.isCursorConnected = true
        let workspace = window.workspaceManager.createWorkspace(
            name: name,
            repoPaths: [root.path],
            ephemeral: true
        )
        try await MCPWindowTestSupport.activateWorkspaceForAgentStart(
            workspace,
            in: window,
            reason: "releaseGatedCursorMCPTests"
        )
        return window
    }

    private func makeManageService(
        window: WindowState,
        openCodeOneShotObservationProvider: AgentMCPModelParameterSupport.OneShotObservationProvider? = nil,
        openCodeCatalogSnapshotProvider: AgentManageMCPToolService.OpenCodeCatalogSnapshotProvider? = nil
    ) -> AgentManageMCPToolService {
        AgentManageMCPToolService(
            toolName: MCPWindowToolName.agentManage,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "release-gated-cursor-model-parameters",
                    windowID: window.windowID
                )
            },
            requireTargetWindow: { window },
            requireSpawnAllowed: { _ in },
            callingAgent: { _ in nil },
            bindCurrentRequestToTab: { _, _ in },
            restrictDiscoveryToRoleLabels: { _ in false },
            openCodeOneShotObservationProvider: openCodeOneShotObservationProvider
                ?? AgentMCPModelParameterSupport.liveOneShotObservationProvider,
            openCodeCatalogSnapshotProvider: openCodeCatalogSnapshotProvider ?? { workspacePath in
                try await OpenCodeACPModelPollingService.shared.discoverOnce(workspacePath: workspacePath)
            }
        )
    }

    private func makeRunService(
        window: WindowState,
        targetTabID: UUID? = nil,
        beforeStartFailure: ((AgentModeViewModel, UUID) throws -> Void)? = nil,
        resumeValueBeforeStartFailure: String? = nil,
        successfulStart: Bool = false,
        observeSuccessfulStart: (([ACPModelParameterSelection]) -> Void)? = nil,
        observeResolvedSelection: ((String?, String?) -> Void)? = nil
    ) -> AgentRunMCPToolService {
        var service = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "release-gated-cursor-model-parameters",
                    windowID: window.windowID
                )
            },
            requireTargetWindow: { window },
            resolveRequestedTabID: { _ in targetTabID },
            resolveSpawnParentSourceTabID: { _ in nil },
            callingAgent: { _ in nil },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { target, message, metadata, agentModeVM, agentRaw, modelRaw, reasoningEffortRaw, _, _, _, _ in
                observeResolvedSelection?(agentRaw, modelRaw)
                if let resumeValueBeforeStartFailure {
                    // Exercise the production control activation/configuration path. A newer
                    // resume is accepted while the old start is waiting to dispatch its prompt.
                    return try await AgentExternalMCPRunStarter.startPreservingCallerBinding(
                        target: target,
                        message: message,
                        metadata: metadata,
                        agentModeVM: agentModeVM,
                        agentRaw: agentRaw,
                        modelRaw: modelRaw,
                        reasoningEffortRaw: reasoningEffortRaw,
                        dispatchInstruction: { sessionID, _, _, _, _ in
                            _ = try await self.makeManageService(window: window).execute(args: [
                                "op": .string("resume_session"),
                                "session_id": .string(sessionID.uuidString),
                                "model_parameters": self.request([("effort", resumeValueBeforeStartFailure)])
                            ])
                            throw MCPError.internalError("Injected provider start failure.")
                        }
                    )
                }
                try beforeStartFailure?(agentModeVM, target.tabID)
                if successfulStart {
                    let session = agentModeVM.session(for: target.tabID)
                    observeSuccessfulStart?(session.acpModelParameterSelections)
                    let snapshot = AgentRunMCPSnapshot(
                        sessionID: target.sessionID ?? UUID(),
                        tabID: target.tabID,
                        sessionName: "Cursor MCP Successful Run",
                        agentRaw: agentRaw,
                        agentDisplayName: agentRaw.flatMap { AgentProviderKind(rawValue: $0)?.displayName },
                        modelRaw: modelRaw,
                        reasoningEffortRaw: reasoningEffortRaw,
                        modelParameterSelections: session.acpModelParameterSelections.map {
                            .init(
                                providerID: $0.providerID.rawValue,
                                baseModelRaw: $0.baseModelRaw,
                                kind: $0.kind.rawValue,
                                configID: $0.configID,
                                valueRaw: $0.valueRaw
                            )
                        },
                        status: .running,
                        statusText: "Test harness running",
                        latestAssistantPreview: nil,
                        interaction: nil,
                        transcriptItemCount: 0,
                        updatedAt: Date(),
                        parentSessionID: session.parentSessionID,
                        failureReason: nil,
                        worktreeBindings: [],
                        activeWorktreeMerges: []
                    )
                    return AgentExternalMCPRunStarter.StartOutcome(snapshot: snapshot, delivery: .startedRun)
                }
                throw MCPError.internalError("Injected provider start failure.")
            }
        )
        service.resolveOracleReviewLaunchSource = { _, targetWindow in
            let workspace = try XCTUnwrap(targetWindow.workspaceManager.activeWorkspace)
            let tabID = try XCTUnwrap(workspace.activeComposeTabID)
            let snapshot = AgentRunOracleReviewLaunchSnapshot(
                route: .explicitWindowActiveCompose,
                windowID: targetWindow.windowID,
                workspaceID: workspace.id,
                tabID: tabID,
                selectionRevision: 0,
                promptText: "",
                selection: StoredSelection(),
                sourceAgentSessionID: nil,
                routedRunID: nil
            )
            return ResolvedAgentRunOracleReviewLaunchSource(
                snapshot: snapshot,
                source: .unavailable(.init(
                    delegationID: UUID(),
                    sourceTabID: tabID,
                    workspaceID: workspace.id,
                    sourceAgentSessionID: nil,
                    sourceAgentRunID: nil,
                    reason: .sourceCaptureFailed("Synthetic MCP release-catalog fixture")
                ))
            )
        }
        return service
    }

    /// Mirrors `makeRunService` for `agent_explore.start`: the caller resolves through the
    /// injected spawn-source tab, and the injected `startRun` observes the staged selections and
    /// task label the explore path delivered before the run starts.
    private func makeExploreService(
        window: WindowState,
        sourceTabID: UUID,
        observeStagedSelections: @escaping ([ACPModelParameterSelection]) -> Void,
        observeTaskLabel: @escaping (AgentModelCatalog.TaskLabelKind?) -> Void
    ) -> AgentExploreMCPToolService {
        AgentExploreMCPToolService(
            toolName: MCPWindowToolName.agentExplore,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "release-gated-cursor-model-parameters",
                    windowID: window.windowID
                )
            },
            requireTargetWindow: { window },
            resolveSpawnSourceTabID: { _ in sourceTabID },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { target, _, _, agentModeVM, agentRaw, modelRaw, _, taskLabelKind, _, _, _ in
                observeTaskLabel(taskLabelKind)
                let session = agentModeVM.session(for: target.tabID)
                observeStagedSelections(session.acpModelParameterSelections)
                let snapshot = AgentRunMCPSnapshot(
                    sessionID: target.sessionID ?? UUID(),
                    tabID: target.tabID,
                    sessionName: "Cursor MCP Explore Run",
                    agentRaw: agentRaw,
                    agentDisplayName: agentRaw.flatMap { AgentProviderKind(rawValue: $0)?.displayName },
                    modelRaw: modelRaw,
                    reasoningEffortRaw: nil,
                    modelParameterSelections: session.acpModelParameterSelections.map {
                        .init(
                            providerID: $0.providerID.rawValue,
                            baseModelRaw: $0.baseModelRaw,
                            kind: $0.kind.rawValue,
                            configID: $0.configID,
                            valueRaw: $0.valueRaw
                        )
                    },
                    status: .running,
                    statusText: "Test harness running",
                    latestAssistantPreview: nil,
                    interaction: nil,
                    transcriptItemCount: 0,
                    updatedAt: Date(),
                    parentSessionID: session.parentSessionID,
                    failureReason: nil,
                    worktreeBindings: [],
                    activeWorktreeMerges: []
                )
                return AgentExternalMCPRunStarter.StartOutcome(snapshot: snapshot, delivery: .startedRun)
            }
        )
    }

    private func request(_ pairs: [(String, String)]) -> Value {
        .array(pairs.map { configID, value in
            .object(["config_id": .string(configID), "value": .string(value)])
        })
    }

    private func selection(value: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: "grok-4.6",
            kind: .thinking,
            configID: "effort",
            valueRaw: value
        )
    }

    private func listedParameterConfigIDs(
        _ value: Value,
        agent: AgentProviderKind = .cursor,
        modelRaw: String
    ) -> [String] {
        let listedAgent = value.objectValue?["agents"]?.arrayValue?.first {
            $0.objectValue?["name"]?.stringValue == agent.displayName
        }
        let model = listedAgent?.objectValue?["models"]?.arrayValue?.first {
            $0.objectValue?["model_id"]?.stringValue == AgentModelSelectionID(
                agentRaw: agent.rawValue,
                modelRaw: modelRaw
            ).rawValue
        }
        return model?.objectValue?["model_parameters"]?.arrayValue?.compactMap {
            $0.objectValue?["config_id"]?.stringValue
        } ?? []
    }

    private func effectiveParameterConfigIDs(_ value: Value) -> [String] {
        value.objectValue?["agent"]?.objectValue?["model_parameters"]?.arrayValue?.compactMap {
            $0.objectValue?["config_id"]?.stringValue
        } ?? []
    }

    private struct Fixture {
        let root: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
