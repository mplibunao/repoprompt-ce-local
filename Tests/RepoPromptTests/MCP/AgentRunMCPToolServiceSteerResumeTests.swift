import Foundation
import MCP
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class AgentRunMCPToolServiceSteerResumeTests: XCTestCase {
    func testSteerCompletedUserOwnedSessionWithoutControlContextReactivatesAndStartsFollowUp() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.runState = .completed

        var service = makeService(window: window)
        var observedText: String?
        service.testDispatchSteerInstruction = { dispatchedSessionID, text, _, agentModeVM in
            observedText = text
            let controlledSession = try XCTUnwrap(agentModeVM.mcpControlledSession(sessionID: dispatchedSessionID))
            XCTAssertIdentical(controlledSession, session)
            XCTAssertFalse(controlledSession.isMCPOriginated)
            XCTAssertTrue(controlledSession.mcpFollowUpRunPending)
            return .startedRun
        }

        let value = try await service.execute(args: [
            "op": .string("steer"),
            "session_id": .string(sessionID.uuidString),
            "message": .string("continue this user-owned session")
        ])

        XCTAssertEqual(observedText, "continue this user-owned session")
        XCTAssertEqual(value.objectValue?["session_id"]?.stringValue, sessionID.uuidString)
        XCTAssertEqual(value.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.running.rawValue)
        XCTAssertFalse(session.isMCPOriginated)
        let context = try XCTUnwrap(session.mcpControlContext)
        let epoch = try XCTUnwrap(context.currentEpoch)
        XCTAssertEqual(epoch.transitionKind, .steering)
        XCTAssertEqual(epoch.ordinal, 1)
        XCTAssertNil(context.pendingEpochTransition)
        let currentRegistration = await AgentRunSessionStore.currentRegistration(for: sessionID)
        XCTAssertEqual(currentRegistration, context.registration)

        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
    }

    func testSteerWaitForInactiveControlPlaneCommandDoesNotPrepareRunEpoch() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        try await viewModel.mcpActivateControlContext(
            forTabID: session.tabID,
            sessionID: sessionID,
            originatingConnectionID: UUID(),
            startPending: true,
            markSessionAsMCPOriginated: true,
            requireInactiveRunState: true
        )
        await viewModel.prepareMCPWaitTrackingForRunStart(session: session)
        // The pending-start flag drops once a runner has taken the run, so the run is already
        // running; dropping it on an idle session would publish that no result was recorded.
        session.runState = .running
        viewModel.setMCPFollowUpRunPending(sessionID: sessionID, false)
        var completedContext = try XCTUnwrap(session.mcpControlContext)
        completedContext.preparedEpoch = nil
        session.mcpControlContext = completedContext
        session.runState = .completed

        let priorContext = try XCTUnwrap(session.mcpControlContext)
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, text, _, _ in
            XCTAssertEqual(text, "/compact")
            return .submittedControlPlaneCommand
        }

        let value = try await service.execute(args: [
            "op": .string("steer"),
            "session_id": .string(sessionID.uuidString),
            "message": .string("/compact"),
            "wait": .bool(true),
            "timeout_seconds": .double(1)
        ])

        XCTAssertEqual(value.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.completed.rawValue)
        XCTAssertEqual(
            value.objectValue?["_meta"]?.objectValue?["delivery"]?.stringValue,
            AgentModeViewModel.MCPInstructionDispatch.submittedControlPlaneCommand.rawValue
        )
        let currentContext = try XCTUnwrap(session.mcpControlContext)
        XCTAssertEqual(currentContext.registration, priorContext.registration)
        XCTAssertEqual(currentContext.currentEpoch, priorContext.currentEpoch)
        XCTAssertNil(currentContext.preparedEpoch)
        XCTAssertNil(currentContext.pendingEpochTransition)
        XCTAssertFalse(session.mcpFollowUpRunPending)

        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
    }

    func testSteerWaitReplacesExpiredPriorRunHandleBeforeWaiting() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        try await viewModel.mcpActivateControlContext(
            forTabID: session.tabID,
            sessionID: sessionID,
            originatingConnectionID: UUID(),
            startPending: true,
            markSessionAsMCPOriginated: true,
            requireInactiveRunState: true
        )
        await viewModel.prepareMCPWaitTrackingForRunStart(session: session)
        viewModel.setMCPFollowUpRunPending(sessionID: sessionID, false)
        // Completed attempts consume their prepared epoch before terminal snapshot retention begins.
        var completedContext = try XCTUnwrap(session.mcpControlContext)
        completedContext.preparedEpoch = nil
        session.mcpControlContext = completedContext
        session.runState = .completed

        let expiredContext = try XCTUnwrap(session.mcpControlContext)
        let expiredCursor = AgentRunSessionStore.WaitCursor(
            registration: expiredContext.registration,
            epoch: expiredContext.currentEpoch
        )
        await AgentRunSessionStore.testExpire(cursor: expiredCursor)
        let priorRegistrationIsActive = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(priorRegistrationIsActive)

        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in .startedRun }
        var waitHookCount = 0
        var replacementRegistration: AgentRunSessionStore.Registration?
        service.beginAgentRunWait = { _, sessionIDs, _ in
            waitHookCount += 1
            XCTAssertEqual(sessionIDs, [sessionID])
            let registration = await AgentRunSessionStore.currentRegistration(for: sessionID)
            XCTAssertNotEqual(registration, expiredContext.registration)
            replacementRegistration = registration
            guard let registration,
                  let cursor = await AgentRunSessionStore.currentCursor(for: registration)
            else {
                XCTFail("The steering run has no current wait cursor")
                return nil
            }
            XCTAssertEqual(cursor.epoch?.transitionKind, .steering)
            XCTAssertEqual(cursor.epoch, session.mcpControlContext?.currentEpoch)
            viewModel.setMCPFollowUpRunPending(sessionID: sessionID, false)
            session.runState = .completed
            guard let snapshot = viewModel.mcpSnapshot(sessionID: sessionID) else {
                XCTFail("The steering run has no completion snapshot")
                return nil
            }
            await AgentRunSessionStore.signalSnapshot(snapshot, cursor: cursor)
            return nil
        }

        let operation = Task { @MainActor in
            do {
                let value = try await service.execute(args: [
                    "op": .string("steer"),
                    "session_id": .string(sessionID.uuidString),
                    "message": .string("wait for this follow-up"),
                    "wait": .bool(true),
                    "timeout_seconds": .double(60)
                ])
                return Result<Value, Error>.success(value)
            } catch {
                return .failure(error)
            }
        }
        defer { operation.cancel() }
        try await startupTestJoin(operation, seconds: 30)
        let value = try await operation.value.get()

        XCTAssertEqual(value.objectValue?["session_id"]?.stringValue, sessionID.uuidString)
        XCTAssertEqual(value.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.completed.rawValue)
        XCTAssertNotEqual(value.objectValue?["status"]?.stringValue, AgentRunMCPSnapshot.Status.expired.rawValue)
        let currentContext = try XCTUnwrap(session.mcpControlContext)
        XCTAssertNotEqual(currentContext.registration, expiredContext.registration)
        XCTAssertEqual(currentContext.registration, replacementRegistration)
        XCTAssertEqual(currentContext.currentEpoch?.transitionKind, .steering)
        XCTAssertEqual(waitHookCount, 1)
        XCTAssertNotEqual(value.objectValue?["_meta"]?.objectValue?["wait_result"]?.stringValue, "timed_out")
        XCTAssertNotEqual(value.objectValue?["_meta"]?.objectValue?["wait_result"]?.stringValue, "expired")

        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
    }

    func testReconstructedSteerAcceptsBeforeLaterBookkeepingFailure() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        viewModel.upsertSessionIndex(
            sessionID: sessionID,
            tabID: UUID(),
            name: "Persisted reconstructed steer",
            lastUserMessageAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000),
            lastRunStateRaw: AgentSessionRunState.completed.rawValue,
            itemCount: 2,
            agentKindRaw: "codex",
            agentModelRaw: "test-model",
            agentReasoningEffortRaw: nil,
            autoEditEnabled: false
        )
        var providerDispatchCount = 0
        var reconstructedTarget: AgentModeViewModel.MCPSessionTarget?
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { dispatchedSessionID, _, _, agentModeVM in
            providerDispatchCount += 1
            let session = try XCTUnwrap(agentModeVM.mcpControlledSession(sessionID: dispatchedSessionID))
            session.runState = .running
            agentModeVM.publishMCPStateChange(for: session)
            return .startedRun
        }
        service.testAfterSteerDispatchBeforeBookkeeping = { target in
            reconstructedTarget = target
            throw MCPError.internalError("synthetic post-dispatch bookkeeping failure")
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(sessionID.uuidString),
                "message": .string("dispatch exactly once before bookkeeping fails")
            ])
            XCTFail("Expected synthetic post-dispatch bookkeeping failure")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("synthetic post-dispatch bookkeeping failure"),
                String(describing: error)
            )
        }

        let target = try XCTUnwrap(reconstructedTarget)
        XCTAssertEqual(target.origin, .createdForSessionResume)
        XCTAssertEqual(try XCTUnwrap(target.recoveryClaim).state, .accepted)
        XCTAssertEqual(providerDispatchCount, 1)
        let discardResult = await viewModel.mcpDiscardSessionTarget(target)
        XCTAssertEqual(discardResult, .complete)
        XCTAssertNotNil(viewModel.session(for: target.tabID, createIfNeeded: false))
        XCTAssertNotNil(window.workspaceManager.composeTab(with: target.tabID))
        XCTAssertEqual(providerDispatchCount, 1)
    }

    func testSteerReactivationDispatchFailureCleansControlContext() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.runState = .completed

        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, agentModeVM in
            let controlledSession = try XCTUnwrap(agentModeVM.mcpControlledSession(sessionID: sessionID))
            XCTAssertIdentical(controlledSession, session)
            XCTAssertTrue(controlledSession.mcpFollowUpRunPending)
            throw MCPError.internalError("synthetic steer dispatch failure")
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(sessionID.uuidString),
                "message": .string("this dispatch fails")
            ])
            XCTFail("Expected steer dispatch failure")
        } catch {
            XCTAssertTrue(String(describing: error).contains("synthetic steer dispatch failure"), String(describing: error))
        }

        XCTAssertNil(session.mcpControlContext)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertFalse(session.isMCPOriginated)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    func testSteerReactivationDispatchFailurePreservesReplacementControlContextButClearsPendingMask() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.runState = .completed

        var replacementActivationID: UUID?
        var replacementRegistration: AgentRunSessionStore.Registration?
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, agentModeVM in
            let controlledSession = try XCTUnwrap(agentModeVM.mcpControlledSession(sessionID: sessionID))
            XCTAssertIdentical(controlledSession, session)
            let originalContext = try XCTUnwrap(controlledSession.mcpControlContext)
            XCTAssertTrue(controlledSession.mcpFollowUpRunPending)

            try await agentModeVM.mcpActivateControlContext(
                forTabID: controlledSession.tabID,
                sessionID: sessionID,
                originatingConnectionID: UUID(),
                startPending: true,
                markSessionAsMCPOriginated: false,
                requireInactiveRunState: true
            )
            let replacementContext = try XCTUnwrap(controlledSession.mcpControlContext)
            XCTAssertNotEqual(replacementContext.activationID, originalContext.activationID)
            replacementActivationID = replacementContext.activationID
            replacementRegistration = replacementContext.registration
            throw MCPError.internalError("synthetic steer dispatch failure after replacement")
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(sessionID.uuidString),
                "message": .string("this dispatch fails after replacement")
            ])
            XCTFail("Expected steer dispatch failure")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("synthetic steer dispatch failure after replacement"),
                String(describing: error)
            )
        }

        let activationID = try XCTUnwrap(replacementActivationID)
        let registration = try XCTUnwrap(replacementRegistration)
        let context = try XCTUnwrap(session.mcpControlContext)
        XCTAssertEqual(context.activationID, activationID)
        XCTAssertEqual(context.registration, registration)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertFalse(session.isMCPOriginated)
        let currentRegistration = await AgentRunSessionStore.currentRegistration(for: sessionID)
        XCTAssertEqual(currentRegistration, registration)

        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
    }

    /// An agent cancels its message to a saved chat while the chat is still being put under its control. Nothing is sent
    /// and the chat is released again. Control that another start took meanwhile stays, with that start's pending flag.
    func testSteerCancelledWhileItTakesControlOfASavedChatSendsNothing() async throws {
        for isReplaced in [false, true] {
            let window = try await makeWindow()
            let viewModel = window.agentModeViewModel
            let sessionID = UUID()
            let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
            session.runState = .completed
            let activation = StartupTestHeldGate()
            defer { activation.release() }
            viewModel.test_afterMCPControlActivation = { [weak viewModel] _ in
                viewModel?.test_afterMCPControlActivation = nil
                await activation.wait()
            }
            var sent: [String] = []
            var service = makeService(window: window)
            service.testDispatchSteerInstruction = { _, text, _, _ in
                sent.append(text)
                return .startedRun
            }
            let steer = StartupTestAgentRunCall("steer", sessionID: sessionID, message: "cancelled", through: service)
            try await queuedStartEventually { activation.isWaiting }

            let reply = await StartupTestAgentRunCall("cancel", sessionID: sessionID, through: service).value()
            XCTAssertEqual(reply?["status_text"]?.stringValue, AgentRunMCPToolService.cancelWithdrewStart)
            XCTAssertFalse(session.mcpFollowUpRunPending)
            let nextOwner = UUID()
            var replacement: AgentModeViewModel.AgentMCPControlContext?
            if isReplaced {
                replacement = try await viewModel.mcpActivateControlContext(
                    forTabID: session.tabID, sessionID: sessionID, originatingConnectionID: nil,
                    startPending: true, pendingStartOwner: nextOwner
                )
            }
            activation.release()

            let refusal = await steer.refusal()
            XCTAssertTrue(refusal.contains(AgentModeViewModel.mcpWithdrawnStartMessage), refusal)
            XCTAssertEqual(sent, [], "replaced: \(isReplaced)")
            XCTAssertEqual(session.mcpControlContext?.activationID, replacement?.activationID)
            let isRegistered = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
            XCTAssertEqual(isRegistered, isReplaced)
            XCTAssertEqual(session.mcpPendingStartOwner, isReplaced ? nextOwner : nil)
            XCTAssertEqual(session.mcpFollowUpRunPending, isReplaced)

            session.mcpFollowUpRunPending = false
            _ = await StartupTestAgentRunCall("steer", sessionID: sessionID, message: "later", through: service).value()
            XCTAssertEqual(sent, ["later"], "replaced: \(isReplaced)")
            await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        }
    }

    /// A follow-up to an idle chat that an agent cancels before it is sent doesn't reach Codex. Another start that took over
    /// the pending flag since keeps it, and otherwise the chat takes the next message.
    func testCancelledFollowUpToAnIdleChatDoesNotReachCodex() async throws {
        for hasAnotherStart in [false, true] {
            let window = try await makeWindow()
            let fixture = try makeQueuedStartFixture()
            let session = fixture.session
            let gate = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(gate)
            var service = makeQueuedStartSteerService(window: window, fixture: fixture)
            startupTestInstallRestoredState(
                on: session,
                items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .completed
            )
            try await fixture.activateMCPControl(startPending: false)
            service.testBeforeSteerDispatch = { await gate.wait() }
            let steer = StartupTestAgentRunCall("steer", sessionID: fixture.sessionID, message: "cancelled", through: service)
            try await queuedStartEventually { gate.isWaiting }

            let label = "another start: \(hasAnotherStart)"
            let reply = await StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service).value()
            XCTAssertEqual(reply?["status_text"]?.stringValue, AgentRunMCPToolService.cancelWithdrewStart, label)
            XCTAssertNil(reply?["assistant_text"], label)
            XCTAssertNotEqual(reply?["status"]?.stringValue, "failed", label)
            XCTAssertFalse(session.mcpFollowUpRunPending, label)
            let nextOwner = UUID()
            if hasAnotherStart {
                fixture.viewModel.mcpBeginOwnedPendingStart(sessionID: fixture.sessionID, owner: nextOwner)
            }
            gate.release()

            let refusal = await steer.refusal()
            XCTAssertTrue(refusal.contains(AgentModeViewModel.mcpWithdrawnStartMessage), "\(label): \(refusal)")
            XCTAssertEqual(fixture.controller.startUserTurnTexts, [], label)
            XCTAssertFalse(session.hasPendingStartup, label)
            XCTAssertEqual(session.mcpPendingStartOwner, hasAnotherStart ? nextOwner : nil, label)
            XCTAssertEqual(session.mcpFollowUpRunPending, hasAnotherStart, label)
            if !hasAnotherStart {
                service.testBeforeSteerDispatch = nil
                _ = await StartupTestAgentRunCall(
                    "steer", sessionID: fixture.sessionID, message: "later", through: service
                ).value()
                try await queuedStartEventually { fixture.controller.startUserTurnTexts == ["later"] }
            }
        }
    }

    /// The first message of a start that an agent cancels while the start still sets up its chat doesn't reach Codex. A run
    /// that another message began and finished in that chat meanwhile keeps its result.
    func testCancelledFirstMessageOfAStartDoesNotReachCodex() async throws {
        for hasAnotherRun in [false, true] {
            let window = try await makeWindow()
            let fixture = try makeQueuedStartFixture()
            let session = fixture.session
            let viewModel = fixture.viewModel
            let gate = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(gate)
            let service = makeQueuedStartSteerService(window: window, fixture: fixture)
            session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
            let start = Task { @MainActor () -> String in
                do {
                    _ = try await AgentExternalMCPRunStarter.startApplyingRequestBindingPolicy(
                        target: .init(tabID: fixture.tabID, sessionID: fixture.sessionID, origin: .existingTab),
                        message: "cancelled",
                        metadata: .init(connectionID: nil, clientName: nil, windowID: nil),
                        bindCurrentRequestToTab: { _, _ in await gate.wait() },
                        agentModeVM: viewModel,
                        agentRaw: nil,
                        modelRaw: nil,
                        reasoningEffortRaw: nil
                    )
                    return ""
                } catch {
                    return String(describing: error)
                }
            }
            fixture.cleanup.join(start)
            try await queuedStartEventually { gate.isWaiting }

            let label = "another run: \(hasAnotherRun)"
            let reply = await StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service).value()
            XCTAssertEqual(reply?["status_text"]?.stringValue, AgentRunMCPToolService.cancelWithdrewStart, label)
            XCTAssertNil(reply?["assistant_text"], label)
            XCTAssertNotEqual(reply?["status"]?.stringValue, "failed", label)
            XCTAssertFalse(session.mcpFollowUpRunPending, label)
            if hasAnotherRun {
                _ = await StartupTestAgentRunCall(
                    "steer", sessionID: fixture.sessionID, message: "later", through: service
                ).value()
                try await queuedStartEventually { fixture.controller.startUserTurnTexts == ["later"] }
                try await queuedStartEventually { !session.hasPendingStartup }
                try await fixture.completeActiveTurn(turnID: "later-turn")
                try await fixture.awaitCompletedTurn()
            }
            gate.release()
            try await startupTestJoin(start)

            let refusal = await start.value
            XCTAssertTrue(refusal.contains(AgentModeViewModel.mcpWithdrawnStartMessage), "\(label): \(refusal)")
            XCTAssertEqual(fixture.controller.startUserTurnTexts, hasAnotherRun ? ["later"] : [], label)
            if hasAnotherRun {
                let seen = await StartupTestAgentRunCall("poll", sessionID: fixture.sessionID, through: service).value()
                XCTAssertEqual(seen?["status"]?.stringValue, "completed")
            }
            XCTAssertFalse(session.hasPendingStartup, label)
            XCTAssertNil(session.mcpPendingStartOwner, label)
            XCTAssertFalse(session.mcpFollowUpRunPending, label)
        }
    }

    func testSteerUnknownSessionIDStillFailsWithoutCreatingRegistration() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let unknownSessionID = UUID()
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("Unknown sessions must not reach dispatch")
            return .startedRun
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(unknownSessionID.uuidString),
                "message": .string("unknown session")
            ])
            XCTFail("Expected unknown session failure")
        } catch {
            XCTAssertTrue(String(describing: error).contains("was not found"), String(describing: error))
        }

        XCTAssertNil(viewModel.mcpControlledSession(sessionID: unknownSessionID))
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: unknownSessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    func testReconstructedSteerRejectsWorkspaceDriftWhenSessionBecomesActiveDuringControlActivation() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.runState = .completed
        let driftWorkspace = window.workspaceManager.createWorkspace(
            name: "Steer Activation Drift \(UUID().uuidString.prefix(8))",
            repoPaths: [FileManager.default.currentDirectoryPath],
            ephemeral: true
        )
        var switchSucceeded = false
        viewModel.test_afterMCPControlActivation = { activatedSession in
            XCTAssertIdentical(activatedSession, session)
            activatedSession.runState = .running
            window.workspaceManager.activeWorkspace = driftWorkspace
            switchSucceeded = window.workspaceManager.activeWorkspace?.id == driftWorkspace.id
        }
        defer { viewModel.test_afterMCPControlActivation = nil }
        var dispatchCount = 0
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            dispatchCount += 1
            return .queuedClaudeInterrupt
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(sessionID.uuidString),
                "message": .string("must reject before the active dispatch branch")
            ])
            XCTFail("Expected workspace drift after reconstructed control activation to reject")
        } catch {
            guard let mcpError = error as? MCPError,
                  case let .invalidParams(message) = mcpError
            else {
                return XCTFail("Expected typed invalidParams workspace rejection, got: \(error)")
            }
            XCTAssertTrue(message?.contains("active workspace") == true, message ?? "missing message")
        }

        XCTAssertTrue(switchSucceeded)
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertNil(session.mcpControlContext)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    func testSteerActiveUncontrolledSessionIsRejected() async throws {
        let window = try await makeWindow()

        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.runState = .running

        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("Active uncontrolled sessions must be rejected before dispatch")
            return .startedRun
        }

        do {
            _ = try await service.execute(args: [
                "op": .string("steer"),
                "session_id": .string(sessionID.uuidString),
                "message": .string("active uncontrolled session")
            ])
            XCTFail("Expected active uncontrolled session rejection")
        } catch {
            XCTAssertTrue(String(describing: error).contains("active but is not controlled"), String(describing: error))
        }

        XCTAssertNil(session.mcpControlContext)
        XCTAssertFalse(session.isMCPOriginated)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    // MARK: - Steering during a queued start

    func testSteerDuringQueuedCodexStartIsRejectedAndTheStartCompletes() async throws {
        let window = try await makeWindow()
        // Codex keeps its start pending until the first native dispatch is accepted; the
        // readiness gate holds it inside the runner, short of that dispatch.
        let fixture = try makeQueuedStartFixture(gatedReadinessCalls: [1])
        try await fixture.activateMCPControl()
        let ticket = try fixture.submit("original start")
        try await queuedStartEventually { fixture.readiness.isWaiting(1) }
        let before = await QueuedStartObservation(fixture)

        let service = makeQueuedStartSteerService(window: window, fixture: fixture)
        try await assertSteerRejectedAsStartupPending(service, fixture: fixture)
        // Cancelling a steer request cannot reach the start either.
        let cancelledSteer = Task { @MainActor in
            try await service.execute(args: Self.steerArgs(sessionID: fixture.sessionID))
        }
        cancelledSteer.cancel()
        _ = await cancelledSteer.result

        let after = await QueuedStartObservation(fixture)
        XCTAssertEqual(after, before)
        XCTAssertTrue(fixture.session.startupTicket === ticket)
        XCTAssertTrue(ticket.isUnresolved)

        fixture.readiness.release(1, ready: true)
        try await startupTestJoin(ticket.task)
        XCTAssertEqual(ticket.phase, .accepted)
        XCTAssertEqual(fixture.controller.startOrResumeCount, 1)
        XCTAssertEqual(fixture.controller.startUserTurnTexts, ["original start"])
        XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
        try await fixture.completeActiveTurn(turnID: "queued-start-turn")
        try await queuedStartEventually {
            fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status == .completed
        }
    }

    func testSteerDuringQueuedClaudeStartIsRejectedAndTheStartReachesItsProvider() async throws {
        let window = try await makeWindow()
        let claude = StartupTestClaudeRecorder()
        let fixture = try makeQueuedStartFixture(claude: claude)
        fixture.session.selectedAgent = .claudeCode
        try await fixture.activateMCPControl()
        // Claude's runner takes the run on entry, so the start is held earlier, while it prepares
        // its MCP epoch.
        let epochGate = StartupTestHeldGate()
        fixture.cleanup.heldGates.append(epochGate)
        let heldFirstPreparation = StartupTestCompletionFlag()
        fixture.viewModel.test_setAfterMCPStoreEpochBegan {
            guard !heldFirstPreparation.value else { return }
            heldFirstPreparation.value = true
            await epochGate.wait()
        }
        let ticket = try fixture.submit("original start")
        try await queuedStartEventually { epochGate.isWaiting }
        XCTAssertEqual(ticket.phase, .preparing)
        let before = await QueuedStartObservation(fixture)

        let service = makeQueuedStartSteerService(window: window, fixture: fixture)
        try await assertSteerRejectedAsStartupPending(service, fixture: fixture)

        let after = await QueuedStartObservation(fixture)
        XCTAssertEqual(after, before)
        XCTAssertTrue(fixture.session.startupTicket === ticket)
        XCTAssertEqual(claude.runtimesCreated, 0)

        epochGate.release()
        try await startupTestJoin(ticket.task)
        XCTAssertEqual(ticket.phase, .accepted)
        try await queuedStartEventually { claude.sentMessages.count == 1 }
        XCTAssertEqual(claude.runtimesCreated, 1)
        XCTAssertEqual(claude.sessionStarts, 1)
        let sent = try XCTUnwrap(claude.sentMessages.first)
        XCTAssertTrue(sent.contains("original start"), sent)
        XCTAssertFalse(sent.contains(Self.steerText), sent)
        XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .running)
    }

    func testSteerAfterTheRunnerOwnsTheRunUsesTheExistingSteeringPath() async throws {
        let window = try await makeWindow()
        for agent in [AgentProviderKind.codexExec, .claudeCode] {
            let claude = StartupTestClaudeRecorder()
            let fixture = try makeQueuedStartFixture(claude: claude)
            fixture.session.selectedAgent = agent
            try await fixture.activateMCPControl()
            let ticket = try fixture.submit("established start")
            try await startupTestJoin(ticket.task)
            XCTAssertEqual(ticket.phase, .accepted, agent.rawValue)
            XCTAssertTrue(fixture.session.runState.isActive, agent.rawValue)

            var service = makeQueuedStartSteerService(window: window, fixture: fixture)
            var dispatchedTexts: [String] = []
            service.testDispatchSteerInstruction = { _, text, _, _ in
                dispatchedTexts.append(text)
                return agent == .codexExec ? .dispatchedCodexTurn : .queuedClaudeInterrupt
            }
            _ = try await service.execute(args: Self.steerArgs(sessionID: fixture.sessionID))

            XCTAssertEqual(dispatchedTexts, [Self.steerText], agent.rawValue)
        }
    }

    func testSteerDuringPendingStartFlagBeforeSubmissionIsRejectedUntilTheFlagIsStale() async throws {
        let window = try await makeWindow()
        let fixture = try makeQueuedStartFixture()
        try await fixture.activateMCPControl(startPending: true)
        XCTAssertNil(fixture.session.unresolvedStartupTicket)

        var service = makeQueuedStartSteerService(window: window, fixture: fixture)
        var dispatchCount = 0
        service.testDispatchSteerInstruction = { _, _, _, _ in
            dispatchCount += 1
            return .startedRun
        }
        try await assertSteerRejectedAsStartupPending(service, fixture: fixture)
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending)

        // A flag that expired with no run work behind it is the stale mask snapshots drop, so it
        // cannot keep refusing steers.
        fixture.releasePendingStartOwnership()
        fixture.session.mcpFollowUpRunPendingUpdatedAt = Date().addingTimeInterval(-60)
        do {
            _ = try await service.execute(args: Self.steerArgs(sessionID: fixture.sessionID))
        } catch {
            XCTFail("A stale pending-start flag refused the steer: \(error)")
        }
        XCTAssertEqual(dispatchCount, 1)
    }

    func testSteerOnUncontrolledSessionWithPendingStartIsRejectedBeforeReactivation() async throws {
        let window = try await makeWindow()
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        let ticket = try XCTUnwrap(session.installStartupTicketIfAbsent())
        defer { session.invalidatePendingStartup(.cancelled) }

        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("A steer during a pending start must not reach dispatch")
            return .startedRun
        }
        do {
            _ = try await service.execute(args: Self.steerArgs(sessionID: sessionID))
            XCTFail("Expected a startup_pending rejection")
        } catch {
            guard let mcpError = error as? MCPError,
                  case let .invalidParams(message) = mcpError
            else {
                return XCTFail("Expected a startup_pending rejection, got \(error)")
            }
            XCTAssertEqual(message, AgentRunMCPToolService.startupPendingSteerRejectionMessage)
        }

        XCTAssertNil(session.mcpControlContext, "the rejected steer left its reactivated control behind")
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.startupTicket === ticket)
        XCTAssertTrue(ticket.isUnresolved)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    func testManualStartAcceptedWhileSteerActivationIsSuspendedRefusesTheActivation() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.selectedAgent = .codexExec
        viewModel.test_agentAvailabilityForRunOverride = { _ in true }
        // A held dispatch-gate turn keeps the manual start queued short of any provider.
        let heldGateTicket = session.codexDispatchSerialGate.issueTicket()
        let heldGateGranted = await session.codexDispatchSerialGate.awaitTurn(heldGateTicket)
        XCTAssertTrue(heldGateGranted)
        let permissionProfileBefore = session.permissionProfile
        let autoEditBefore = session.autoEditEnabled
        var manualStart: AgentRunStartupTicket?
        viewModel.test_afterMCPControlRegistration = { _ in
            XCTAssertEqual(viewModel.submitUserTurn(text: "manual start", tabID: session.tabID), .submitted)
            manualStart = session.unresolvedStartupTicket
        }
        defer {
            viewModel.test_afterMCPControlRegistration = nil
            viewModel.test_agentAvailabilityForRunOverride = nil
        }

        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("A steer refused during its activation must not reach dispatch")
            return .startedRun
        }
        do {
            _ = try await service.execute(args: Self.steerArgs(sessionID: sessionID))
            XCTFail("Expected a startup_pending rejection")
        } catch {
            guard let mcpError = error as? MCPError,
                  case let .invalidParams(message) = mcpError
            else {
                return XCTFail("Expected a startup_pending rejection, got \(error)")
            }
            XCTAssertEqual(message, AgentRunMCPToolService.startupPendingSteerRejectionMessage)
        }

        let ticket = try XCTUnwrap(manualStart, "the manual start was not accepted during activation")
        XCTAssertNil(session.mcpControlContext, "the refused activation installed MCP control")
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertNil(session.mcpPendingStartOwner)
        XCTAssertEqual(session.permissionProfile, permissionProfileBefore)
        XCTAssertEqual(session.autoEditEnabled, autoEditBefore)
        XCTAssertTrue(session.startupTicket === ticket)
        XCTAssertTrue(ticket.isUnresolved)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)

        session.invalidatePendingStartup(.cancelled)
        session.codexDispatchSerialGate.finish(heldGateTicket)
        try await startupTestJoin(ticket.task)
    }

    // MARK: - Steering during a compaction

    /// A steer into a controlled chat is refused with the reason, also when the chat's previous turn
    /// completed and while the `/compact` still waits for a cold Codex. The chat shows the same text
    /// and is otherwise left as it was.
    func testSteerDuringACompactionIsRefusedAndTheChatShowsWhy() async throws {
        let window = try await makeWindow()
        let fixture = try makeQueuedStartFixture()
        let session = fixture.session
        startupTestInstallRestoredState(
            on: session,
            items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
            persistedRunState: .completed
        )
        session.codexConversationID = "startup-ticket-test"
        try await fixture.activateMCPControl(startPending: false)
        let resume = StartupTestHeldGate()
        fixture.cleanup.heldGates.append(resume)
        fixture.controller.startupHook = { _ in await resume.wait() }
        var notices: [AgentComposerNotice] = []
        let subscription = fixture.viewModel.ui.composer.notices.sink { notices.append($0) }
        defer { subscription.cancel() }
        var service = makeQueuedStartSteerService(window: window, fixture: fixture)
        service.testBeforeSteerDispatch = {
            XCTFail("a refused steer reported a queued start to everyone who polls the chat")
        }
        XCTAssertEqual(
            fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
            .submittedControlPlaneCommand
        )
        try await queuedStartEventually { resume.isWaiting }

        for phase in ["cold start", "running"] {
            if phase == "running" {
                resume.release()
                try await queuedStartEventually {
                    session.items.contains { $0.text == "Requested Codex context compaction." }
                }
                XCTAssertTrue(session.runState.isActive)
            }
            notices = []
            let before = await QueuedStartObservation(fixture)
            await assertSteerRefusedForCompaction(service, sessionID: fixture.sessionID, phase)
            let after = await QueuedStartObservation(fixture)
            XCTAssertEqual(after, before, phase)
            XCTAssertEqual(
                notices,
                [AgentComposerNotice(tabID: fixture.tabID, message: AgentModeViewModel.codexCompactionRefusalMessage)],
                phase
            )
        }
        XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
        XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
    }

    /// A steer into a chat that a person is compacting is refused before the chat is put under the
    /// agent's control, while the command waits and while the compaction runs.
    func testSteerIntoAChatAPersonIsCompactingDoesNotTakeControl() async throws {
        let window = try await makeWindow()
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.selectedAgent = .codexExec
        session.runState = .completed
        _ = session.acceptCodexCompaction()
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("A steer refused for a compaction must not reach dispatch")
            return .startedRun
        }

        for phase in ["waiting", "running"] {
            if phase == "running" {
                session.attachCodexCompaction(to: session.beginRunAttempt(source: "test.compaction"))
                session.runState = .running
            }
            await assertSteerRefusedForCompaction(service, sessionID: sessionID, phase)
            XCTAssertNil(session.mcpControlContext, phase)
            XCTAssertFalse(session.mcpFollowUpRunPending, phase)
            let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
            XCTAssertFalse(hasActiveRegistration, phase)
        }
    }

    /// A `/compact` accepted while a steer is putting the chat under the agent's control refuses that
    /// control, so the chat's permission profile and automatic edits stay the person's.
    func testCompactionAcceptedWhileSteerActivationIsSuspendedRefusesTheActivation() async throws {
        let window = try await makeWindow()
        let viewModel = window.agentModeViewModel
        let sessionID = UUID()
        let session = try await makeWorkspaceOwnedSession(in: window, sessionID: sessionID)
        session.isMCPOriginated = false
        session.selectedAgent = .codexExec
        let permissionProfileBefore = session.permissionProfile
        let autoEditBefore = session.autoEditEnabled
        var registered = false
        viewModel.test_afterMCPControlRegistration = { _ in
            _ = session.acceptCodexCompaction()
            registered = true
        }
        defer { viewModel.test_afterMCPControlRegistration = nil }
        var service = makeService(window: window)
        service.testDispatchSteerInstruction = { _, _, _, _ in
            XCTFail("A steer refused during its activation must not reach dispatch")
            return .startedRun
        }

        await assertSteerRefusedForCompaction(service, sessionID: sessionID, "during activation")

        XCTAssertTrue(registered)
        XCTAssertNil(session.mcpControlContext, "the refused activation installed MCP control")
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertNil(session.mcpPendingStartOwner)
        XCTAssertEqual(session.permissionProfile, permissionProfileBefore)
        XCTAssertEqual(session.autoEditEnabled, autoEditBefore)
        let hasActiveRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
        XCTAssertFalse(hasActiveRegistration)
    }

    func testSlowExternalStartKeepsItsPendingFlagPastTheMaskExpiry() async throws {
        let window = try await makeWindow()
        let fixture = try makeQueuedStartFixture()
        let start = try await beginHeldExternalStart(on: fixture, message: "slow external start")
        let viewModel = fixture.viewModel

        // The start is still preparing well past the mask's expiry.
        fixture.session.mcpFollowUpRunPendingUpdatedAt = Date().addingTimeInterval(-60)
        XCTAssertEqual(viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .running)
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending, "a snapshot dropped the flag of a start still preparing")
        let service = makeQueuedStartSteerService(window: window, fixture: fixture)
        try await assertSteerRejectedAsStartupPending(service, fixture: fixture)
        XCTAssertEqual(
            viewModel.submitUserTurn(text: "manual message", tabID: fixture.tabID),
            .blocked(message: AgentModeViewModel.manualSubmissionDuringStartupMessage)
        )

        try await finishHeldExternalStart(start, on: fixture)
        XCTAssertEqual(fixture.controller.startUserTurnTexts, ["slow external start"])
    }

    func testExpiredSupersedingMaskLeavesAPreparingStartsFlagAndOwner() async throws {
        let window = try await makeWindow()
        let fixture = try makeQueuedStartFixture()
        let start = try await beginHeldExternalStart(on: fixture, message: "start behind an expired mask")
        let owner = try XCTUnwrap(fixture.session.mcpPendingStartOwner)
        fixture.session.pendingSupersedingTurnCompletions = 1
        fixture.session.pendingSupersedingTurnCompletionsUpdatedAt = Date().addingTimeInterval(-60)

        XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .running)

        XCTAssertEqual(fixture.session.pendingSupersedingTurnCompletions, 0, "the expired superseding mask was kept")
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending, "the expired superseding mask took the live start's flag")
        XCTAssertEqual(fixture.session.mcpPendingStartOwner, owner)
        let service = makeQueuedStartSteerService(window: window, fixture: fixture)
        try await assertSteerRejectedAsStartupPending(service, fixture: fixture)
        XCTAssertEqual(
            fixture.viewModel.submitUserTurn(text: "manual message", tabID: fixture.tabID),
            .blocked(message: AgentModeViewModel.manualSubmissionDuringStartupMessage)
        )

        try await finishHeldExternalStart(start, on: fixture)
        XCTAssertEqual(fixture.controller.startUserTurnTexts, ["start behind an expired mask"])
    }

    /// An `agent_run start` through the real external starter, held after activation and
    /// configuration, just before it dispatches its first instruction.
    private struct HeldExternalStart {
        let dispatchGate: StartupTestHeldGate
        let finished: StartupTestCompletionFlag
    }

    private func beginHeldExternalStart(
        on fixture: StartupTestSessionFixture,
        message: String
    ) async throws -> HeldExternalStart {
        fixture.session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
        let viewModel = fixture.viewModel
        let sessionID = fixture.sessionID
        fixture.cleanup.afterStartsSettle.append {
            await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        }
        let dispatchGate = StartupTestHeldGate()
        fixture.cleanup.heldGates.append(dispatchGate)
        let finished = StartupTestCompletionFlag()
        let starter = Task { @MainActor in
            _ = try? await AgentExternalMCPRunStarter.startPreservingCallerBinding(
                target: AgentModeViewModel.MCPSessionTarget(
                    tabID: fixture.tabID,
                    sessionID: sessionID,
                    origin: .existingTab
                ),
                message: message,
                metadata: MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "agent-run-steer-resume-tests",
                    windowID: nil
                ),
                agentModeVM: viewModel,
                agentRaw: nil,
                modelRaw: nil,
                reasoningEffortRaw: nil,
                dispatchInstruction: { sessionID, _, message, workflow, agentModeVM in
                    await dispatchGate.wait()
                    return try await agentModeVM.mcpDispatchInstruction(
                        sessionID: sessionID,
                        text: message,
                        allowStartingRun: true,
                        workflow: workflow
                    )
                }
            )
            finished.value = true
        }
        fixture.cleanup.join(starter)
        try await queuedStartEventually { dispatchGate.isWaiting }
        XCTAssertTrue(fixture.session.mcpFollowUpRunPending)
        XCTAssertNotNil(fixture.session.mcpPendingStartOwner)
        XCTAssertNil(fixture.session.unresolvedStartupTicket)
        return HeldExternalStart(dispatchGate: dispatchGate, finished: finished)
    }

    /// Lets the held start dispatch and requires it to be accepted, handing its pending-start
    /// ownership to the ticket.
    private func finishHeldExternalStart(
        _ start: HeldExternalStart,
        on fixture: StartupTestSessionFixture
    ) async throws {
        start.dispatchGate.release()
        try await queuedStartEventually { start.finished.value }
        let ticket = try XCTUnwrap(fixture.session.startupTicket)
        fixture.cleanup.tickets.append(ticket)
        try await startupTestJoin(ticket.task)
        XCTAssertEqual(ticket.phase, .accepted)
        XCTAssertNil(fixture.session.mcpPendingStartOwner)
    }

    private static let steerText = "steer sent while the start is queued"

    private static func steerArgs(sessionID: UUID) -> [String: Value] {
        [
            "op": .string("steer"),
            "session_id": .string(sessionID.uuidString),
            "message": .string(steerText)
        ]
    }

    /// Everything a rejected steer must leave as it found it: the session's identity and MCP
    /// activation, its epochs in the context and the store, the transcript, the startup ticket and
    /// its task, the run attempt, and how far provider startup got.
    private struct QueuedStartObservation: Equatable {
        let agentSessionID: UUID?
        let activationID: UUID?
        let activationGeneration: UInt64
        let registration: AgentRunSessionStore.Registration?
        let currentEpoch: AgentRunTurnEpoch?
        let preparedEpoch: AgentRunTurnEpoch?
        let hasPendingEpochTransition: Bool
        let storeEpoch: AgentRunTurnEpoch?
        let followUpRunPending: Bool
        let itemIDs: [UUID]
        let ticket: ObjectIdentifier?
        let ticketPhase: AgentRunStartupTicket.Phase?
        let ticketTaskIsCancelled: Bool?
        let runID: UUID?
        let runAttemptID: UUID?
        let runState: AgentSessionRunState
        let readinessCalls: Int
        let codexStarts: Int

        @MainActor
        init(_ fixture: StartupTestSessionFixture) async {
            let session = fixture.session
            let context = session.mcpControlContext
            agentSessionID = session.activeAgentSessionID
            activationID = context?.activationID
            activationGeneration = session.mcpControlActivationGeneration
            registration = context?.registration
            currentEpoch = context?.currentEpoch
            preparedEpoch = context?.preparedEpoch
            hasPendingEpochTransition = context?.pendingEpochTransition != nil
            storeEpoch = if let registration = context?.registration {
                await AgentRunSessionStore.currentEpoch(for: registration)
            } else {
                nil
            }
            followUpRunPending = session.mcpFollowUpRunPending
            itemIDs = session.items.map(\.id)
            ticket = session.startupTicket.map(ObjectIdentifier.init)
            ticketPhase = session.startupTicket?.phase
            ticketTaskIsCancelled = session.startupTicket?.task?.isCancelled
            runID = session.runID
            runAttemptID = session.activeRunAttemptID
            runState = session.runState
            readinessCalls = fixture.readiness.callCount
            codexStarts = fixture.controller.startOrResumeCount
        }
    }

    private func makeQueuedStartFixture(
        gatedReadinessCalls: Set<Int> = [],
        claude: StartupTestClaudeRecorder? = nil
    ) throws -> StartupTestSessionFixture {
        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentRunQueuedStartSteer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        let readiness = StartupTestGatedReadiness(gatedCalls: gatedReadinessCalls)
        let controller = StartupTestCodexController(gatesStartup: false)
        let fixture = StartupTestSessionFixture(
            viewModel: startupTestMakeViewModel(
                storageRoot: storageRoot,
                readiness: readiness,
                controller: controller,
                claude: claude
            ),
            session: startupTestCodexSession(),
            readiness: readiness,
            controller: controller
        )
        addTeardownBlock { @MainActor in
            await fixture.tearDown()
            try? FileManager.default.removeItem(at: storageRoot)
        }
        return fixture
    }

    private func makeQueuedStartSteerService(
        window: WindowState,
        fixture: StartupTestSessionFixture
    ) -> AgentRunMCPToolService {
        var service = makeService(window: window)
        service.testAgentModeViewModel = fixture.viewModel
        return service
    }

    /// Steers the fixture's session and requires the retryable `startup_pending` rejection. The
    /// steer runs in a tracked task with a deadline, so a steer that is wrongly accepted and then
    /// waits on the held start fails here instead of hanging the suite.
    private func assertSteerRejectedAsStartupPending(
        _ service: AgentRunMCPToolService,
        fixture: StartupTestSessionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let outcome = QueuedStartSteerOutcome()
        let sessionID = fixture.sessionID
        try await startupTestSettle(on: fixture, file: file, line: line) {
            do {
                _ = try await service.execute(args: Self.steerArgs(sessionID: sessionID))
                outcome.error = nil
            } catch {
                outcome.error = error
            }
        }
        guard let mcpError = outcome.error as? MCPError,
              case let .invalidParams(message) = mcpError
        else {
            return XCTFail(
                "Expected a startup_pending rejection, got \(String(describing: outcome.error))",
                file: file,
                line: line
            )
        }
        XCTAssertEqual(message, AgentRunMCPToolService.startupPendingSteerRejectionMessage, file: file, line: line)
    }

    private func assertSteerRefusedForCompaction(
        _ service: AgentRunMCPToolService,
        sessionID: UUID,
        _ context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var args = Self.steerArgs(sessionID: sessionID)
        args["wait"] = .bool(true)
        args["timeout_seconds"] = .double(1)
        do {
            let value = try await service.execute(args: args)
            XCTFail("\(context): the steer was answered with \(value)", file: file, line: line)
        } catch {
            guard case let .invalidParams(message)? = error as? MCPError else {
                return XCTFail("\(context): \(error)", file: file, line: line)
            }
            XCTAssertEqual(message, AgentModeViewModel.codexCompactionRefusalMessage, context, file: file, line: line)
        }
    }

    private func queuedStartEventually(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        struct ConditionTimeout: Error {}
        if await startupTestWaitBounded(until: condition) {
            return
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
        throw ConditionTimeout()
    }

    private func makeWindow() async throws -> WindowState {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            window.beginClose()
            // Window teardown suppresses UI root unloading while closing.
            await window.workspaceFilesViewModel.unloadAllRootFolders()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)

        try await MCPWindowTestSupport.waitForInitialization(of: window)
        // New workspaces have a normalized blank tab whose switch load needs Agent Mode active.
        window.agentModeViewModel.setAgentModeActive(true)
        let workspace = window.workspaceManager.createWorkspace(
            name: "Steer Resume \(UUID().uuidString.prefix(8))",
            repoPaths: [FileManager.default.currentDirectoryPath],
            ephemeral: true
        )
        try await MCPWindowTestSupport.activateWorkspaceForAgentStart(
            workspace,
            in: window,
            reason: "agentRunSteerResumeTests"
        )
        return window
    }

    private func makeWorkspaceOwnedSession(
        in window: WindowState,
        sessionID: UUID
    ) async throws -> AgentModeViewModel.TabSession {
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let tabID = try XCTUnwrap(workspace.activeComposeTabID)
        let session = await window.agentModeViewModel.ensureSessionReady(tabID: tabID)
        let binding = window.agentModeViewModel.test_installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            compareAndSetInWorkspaceID: workspace.id
        )
        XCTAssertNotNil(binding)
        return session
    }

    private func makeService(window: WindowState) -> AgentRunMCPToolService {
        AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: {
                MCPServerViewModel.RequestMetadata(
                    connectionID: UUID(),
                    clientName: "agent-run-steer-resume-tests",
                    windowID: window.windowID
                )
            },
            requireTargetWindow: { window },
            resolveRequestedTabID: { _ in nil },
            resolveSpawnParentSourceTabID: { _ in nil },
            callingAgent: { _ in nil },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { _, _, _, _, _, _, _, _, _, _, _ in
                throw MCPError.internalError("startRun should not be used by steer resume tests")
            }
        )
    }
}

@MainActor
private final class QueuedStartSteerOutcome {
    var error: Error?
}
