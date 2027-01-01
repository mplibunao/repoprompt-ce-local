import Foundation
import MCP
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

#if DEBUG
    /// MCP snapshot status for sessions whose latest submission has no terminal result yet:
    /// neither idleness nor an expired startup mask is evidence of completion, and an accepted
    /// start that still owns its ticket stays running however long it takes.
    @MainActor
    final class AgentRunStartupSnapshotTests: XCTestCase {
        private var storageRoot: URL!

        override func setUp() async throws {
            try await super.setUp()
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentRunStartupSnapshotTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            if let storageRoot {
                try? FileManager.default.removeItem(at: storageRoot)
            }
            storageRoot = nil
            try await super.tearDown()
        }

        func testIdleUserOnlySessionPastTheStartupMaskReportsUnrecordedFailure() async throws {
            let fixture = makeFixture()
            try await fixture.activateMCPControl(startPending: true)
            fixture.releasePendingStartOwnership()
            fixture.session.appendItem(.user("prompt that never ran"))
            fixture.session.mcpFollowUpRunPendingUpdatedAt = Date().addingTimeInterval(-20)

            let snapshot = try XCTUnwrap(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID))

            XCTAssertEqual(snapshot.status, .failed)
            XCTAssertEqual(snapshot.statusText, AgentModeViewModel.mcpUnrecordedTerminalStatusText)
            XCTAssertEqual(snapshot.failureReason, .agentError)
        }

        func testSlowTicketOwnedStartStaysRunningPastTheStartupMask() async throws {
            let fixture = makeFixture()
            try await fixture.activateMCPControl(startPending: true)
            // Holding epoch preparation keeps the start ahead of its runner: idle, no agent task.
            let epochGate = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(epochGate)
            fixture.viewModel.test_setAfterMCPStoreEpochBegan { await epochGate.wait() }
            let ticket = try fixture.submit("slow start")
            try await eventually { epochGate.isWaiting }
            XCTAssertEqual(fixture.session.runState, .idle)
            XCTAssertNil(fixture.session.agentTask)

            fixture.session.mcpFollowUpRunPendingUpdatedAt = Date().addingTimeInterval(-20)
            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .running)
            XCTAssertTrue(fixture.session.mcpFollowUpRunPending, "the expired mask was cleared under a ticket-owned start")

            // A start preparing a successor epoch runs without the pending flag.
            fixture.session.mcpFollowUpRunPending = false
            let snapshot = try XCTUnwrap(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID))
            XCTAssertEqual(snapshot.status, .running)
            XCTAssertEqual(snapshot.statusText, AgentRunMCPSnapshot.startupPendingStatusText)
            XCTAssertTrue(ticket.isUnresolved)
        }

        func testStartWaitingAtReadinessWithoutPendingFlagStaysRunning() async throws {
            let fixture = makeFixture(gatedReadinessCalls: [1])
            try await fixture.activateMCPControl(startPending: true)
            _ = try fixture.submit("waiting at readiness")
            try await eventually { fixture.readiness.isWaiting(1) }
            fixture.viewModel.setMCPFollowUpRunPending(sessionID: fixture.sessionID, false)
            XCTAssertEqual(fixture.session.runState, .idle)

            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .running)
        }

        func testSwitchCancelsAStartWaitingForCodex() async throws {
            let fixture = makeFixture(gatedReadinessCalls: [1])
            try await fixture.activateMCPControl(startPending: true)
            let ticket = try fixture.submit("waiting at readiness")
            try await eventually { fixture.readiness.isWaiting(1) }
            let provider = AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: fixture.viewModel)

            try await settleWithin(on: fixture) { await provider.cancelSwitchSessions() }
            fixture.readiness.release(1, ready: true)
            try await startupTestJoin(ticket.task)

            XCTAssertEqual(fixture.controller.startUserTurnTexts, [], "The switch must cancel the pending start")
        }

        func testNewerUndispatchedSubmissionDoesNotReportThePreviousCompletion() async throws {
            let fixture = makeFixture()
            startupTestInstallRestoredState(
                on: fixture.session,
                items: [.user("earlier", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .idle
            )
            fixture.session.transcript.turns[fixture.session.transcript.turns.count - 1].terminalState = .completed
            try await fixture.activateMCPControl(startPending: false)
            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .completed)

            fixture.session.appendItem(.user("newer, never dispatched"))

            let snapshot = try XCTUnwrap(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID))
            XCTAssertNotEqual(snapshot.status, .completed)
            XCTAssertEqual(snapshot.status, .failed)
            XCTAssertEqual(snapshot.statusText, AgentModeViewModel.mcpUnrecordedTerminalStatusText)
        }

        // MARK: - Control-plane commands

        /// A control-plane command is not a run start: it claims no startup ticket, and a
        /// compaction that fails to start leaves the previous run's result in place.
        func testFailedCompactionStartKeepsThePreviousCompletedResult() async throws {
            let fixture = makeFixture()
            fixture.controller.compactError = NSError(
                domain: "AgentRunStartupSnapshotTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "compaction unavailable"]
            )
            startupTestInstallRestoredState(
                on: fixture.session,
                items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .completed
            )
            fixture.session.codexConversationID = "startup-ticket-test"
            try await fixture.activateMCPControl(startPending: false)

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            XCTAssertNil(fixture.session.unresolvedStartupTicket, "a control-plane command claimed a startup ticket")
            try await eventually { fixture.session.items.contains { $0.kind == .error } }

            XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .error }.map(\.text),
                ["Codex context compaction failed: compaction unavailable"]
            )
            XCTAssertEqual(fixture.session.runState, .completed, "the failed compaction replaced the previous result")
            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .completed)
        }

        func testColdCompactionWithoutEventsCompletesThroughTheWatchdog() async throws {
            let fixture = makeFixture(
                codexStallWatchdogPollIntervalNanos: 10_000_000,
                codexStallWatchdogProbeThreshold: 0.05,
                codexStallWatchdogRecoveryThreshold: 0.1
            )
            fixture.session.codexConversationID = "startup-ticket-test"
            fixture.session.codexNeedsReconnect = true
            fixture.controller.snapshotLatestTurnStatus = .completed
            let recorder = StartupTestPublicationRecorder()
            recorder.install(on: fixture.viewModel)
            _ = try await fixture.activateMCPControl(startPending: false)

            XCTAssertFalse(fixture.viewModel.testRunServiceWasMaterialized)
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )

            try await eventually(seconds: 5) { recorder.revisions.count == 1 }

            XCTAssertTrue(fixture.viewModel.testRunServiceWasMaterialized)
            XCTAssertEqual(fixture.session.runState, .completed)
            XCTAssertNil(fixture.session.codexPendingTurnKind)
            XCTAssertEqual(recorder.revisions.count, 1)
            XCTAssertEqual(recorder.revisions.first?.terminalState, .completed)
            XCTAssertEqual(fixture.controller.startOrResumeCount, 2)
            XCTAssertGreaterThanOrEqual(fixture.controller.snapshotReadCount, 2)
            XCTAssertEqual(fixture.controller.compactCallCount, 1)
            XCTAssertTrue(fixture.controller.startUserTurnTexts.isEmpty)
            XCTAssertTrue(fixture.session.items.allSatisfy { $0.kind != .user })
            // The finished turn can be an earlier one, so it doesn't show that the context was compacted.
            XCTAssertNil(fixture.session.contextCompactedAt)

            // The settled run ends the compaction's attempt, so the chat takes a message again.
            _ = try fixture.submit("after the settled compaction")
            try await eventually { fixture.controller.startUserTurnTexts == ["after the settled compaction"] }
        }

        /// A failed request can outlive cancellation; it must not rewrite the committed result
        /// or the store's settled projection.
        func testCompactionFailureAfterCancellationKeepsTheCancellation() async throws {
            let fixture = makeFixture()
            let registration = try await fixture.beginHeldFailingCompaction()

            // The held fake emits no native progress events. Its observed running snapshot must
            // reach the store before the baseline, rather than race the failed request's release.
            fixture.viewModel.publishMCPStateChange(for: fixture.session)
            try await eventually {
                await AgentRunSessionStore.snapshot(for: registration)?.status == .running
            }

            try await settleWithin(on: fixture) {
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID, completion: .terminalPublished)
            }
            XCTAssertEqual(fixture.session.runState, .cancelled)
            let baseline = await AgentRunSessionStore.snapshot(for: registration)
            let storedAtCancellation = try XCTUnwrap(baseline)
            try await fixture.releaseCompactionFailure()

            XCTAssertEqual(fixture.session.runState, .cancelled, "the failed request restored the result before the cancellation")
            XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.terminalState, .cancelled)
            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .cancelled)
            let stored = await AgentRunSessionStore.snapshot(for: registration)
            XCTAssertEqual(stored?.status, storedAtCancellation.status, "the failed request changed the stored result")
            XCTAssertNotEqual(stored?.status, .completed)
        }

        /// A compaction request that fails after a successor took the session leaves the
        /// successor's attempt and state alone.
        func testCompactionFailureAfterASuccessorStartedLeavesTheSuccessorAlone() async throws {
            let fixture = makeFixture(gatedReadinessCalls: [1])
            let registration = try await fixture.beginHeldFailingCompaction()
            let compactionCursor = try XCTUnwrap(fixture.viewModel.mcpWaitCursor(sessionID: fixture.sessionID))
            try await settleWithin(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }

            // Stop ends the compaction's attempt, so the chat takes a message while the request is
            // still outstanding.
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "successor", tabID: fixture.tabID), .submitted)
            let successorTicket = try XCTUnwrap(fixture.session.unresolvedStartupTicket)
            fixture.cleanup.tickets.append(successorTicket)
            try await eventually { fixture.readiness.isWaiting(1) }
            let successorOwnership = try XCTUnwrap(fixture.session.activeRunOwnership)
            let successorRunState = fixture.session.runState
            let successorCursor = try XCTUnwrap(fixture.viewModel.mcpWaitCursor(sessionID: fixture.sessionID))
            XCTAssertEqual(successorCursor.registration, registration)
            XCTAssertNotEqual(successorCursor, compactionCursor)
            let successorEpoch = try XCTUnwrap(successorOwnership.turnEpoch)
            XCTAssertEqual(successorCursor.epoch, successorEpoch)
            let successorSnapshot = try XCTUnwrap(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID))
            await AgentRunSessionStore.signalSnapshot(successorSnapshot, cursor: successorCursor)
            try await fixture.releaseCompactionFailure()

            XCTAssertEqual(fixture.session.activeRunOwnership, successorOwnership, "the failed request ended the successor's attempt")
            XCTAssertEqual(fixture.session.runState, successorRunState)
            XCTAssertEqual(fixture.viewModel.mcpWaitCursor(sessionID: fixture.sessionID), successorCursor)
            let storedCursor = await AgentRunSessionStore.currentCursor(for: registration)
            XCTAssertEqual(storedCursor, successorCursor)
            let stored = await AgentRunSessionStore.snapshot(for: successorCursor)
            XCTAssertEqual(stored?.status, .running)

            fixture.readiness.release(1, ready: true)
            try await eventually { fixture.controller.startUserTurnTexts == ["successor"] }
        }

        // MARK: - Sends during a compaction

        private let compactionRefusal = AgentModeViewModel.codexCompactionRefusalMessage

        /// From the moment `/compact` is accepted until its run ends, every send is refused before it
        /// changes anything, also after a replaced controller cleared the turns the session tracked.
        /// Once the run ends, the same message reaches Codex.
        func testSendsDuringACompactionAreRefusedUntilItFinishes() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let resumeHold = StartupTestHeldGate()
            let compactHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(contentsOf: [resumeHold, compactHold])
            fixture.controller.startupHook = { _ in await resumeHold.wait() }
            fixture.controller.compactHold = compactHold
            startupTestInstallRestoredState(
                on: session,
                items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .completed
            )
            session.codexConversationID = "startup-ticket-test"
            try await fixture.activateMCPControl(startPending: false)

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            let draft = RefusedDraft(
                message: "message sent during the compaction",
                image: AgentImageAttachment(source: .url("https://example.invalid/kept.png")),
                taggedFile: AgentTaggedFileAttachment(relativePath: "Sources/Kept.swift", displayName: "Kept.swift"),
                workflow: AgentWorkflow.build.definition
            )
            draft.stage(on: session)

            try await assertSendsAreRefused(draft, on: fixture, at: "right after acceptance")
            try await eventually { resumeHold.isWaiting }
            try await assertSendsAreRefused(draft, on: fixture, at: "during the cold resume")
            resumeHold.release()
            try await eventually { compactHold.isWaiting }
            try await assertSendsAreRefused(draft, on: fixture, at: "during the compaction request")
            compactHold.release()
            try await eventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "compaction-turn"),
                session: session,
                sourceController: fixture.controller
            )
            XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnKind, .compact)
            try await assertSendsAreRefused(draft, on: fixture, at: "after the turn started")
            // Replacing the controller, as the stall watchdog and transport recovery do during a run,
            // clears the turns the session tracked.
            session.codexController = StartupTestCodexController(gatesStartup: false)
            session.codexController = fixture.controller
            XCTAssertNil(session.codexAuthoritativeActiveTurn, "the replacement kept the tracked turn")
            try await assertSendsAreRefused(draft, on: fixture, at: "after the controller was replaced")

            try await fixture.completeActiveTurn(turnID: "compaction-turn")
            try await fixture.awaitCompletedTurn()
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: draft.message, tabID: fixture.tabID), .submitted)
            let ticket = try XCTUnwrap(session.unresolvedStartupTicket)
            fixture.cleanup.tickets.append(ticket)
            try await eventually { !fixture.controller.startUserTurnTexts.isEmpty }
            XCTAssertEqual(fixture.controller.startUserTurnTexts.count, 1)
            XCTAssertTrue(fixture.controller.startUserTurnTexts[0].contains(draft.message))
        }

        /// A `/compact` whose cold resume fails never begins a compaction, so its refusal ends with
        /// its command instead of leaving the chat refusing messages for good.
        func testMessageIsAcceptedAfterACompactionThatCouldNotStart() async throws {
            let fixture = makeFixture()
            fixture.session.codexConversationID = "startup-ticket-test"
            fixture.controller.startupError = NSError(
                domain: "AgentRunStartupSnapshotTests",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "resume unavailable"]
            )

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { fixture.session.items.contains { $0.kind == .error } }
            XCTAssertEqual(fixture.controller.compactCallCount, 0)
            fixture.controller.startupError = nil

            _ = try fixture.submit("after the failed compaction")
            try await eventually { fixture.controller.startUserTurnTexts == ["after the failed compaction"] }
        }

        /// Stop ends a compaction's attempt while its request is outstanding, so a second `/compact`
        /// is accepted then. The first request failing afterwards must not end the second command's
        /// refusal.
        func testLateFailureOfAStoppedCompactionKeepsTheNextOneRefusing() async throws {
            let fixture = makeFixture()
            _ = try await fixture.beginHeldFailingCompaction()
            try await settleWithin(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
            let resumeHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(resumeHold)
            fixture.controller.startupHook = { _ in await resumeHold.wait() }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { resumeHold.isWaiting }

            try await fixture.releaseCompactionFailure()

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "sent while the second /compact resumes", tabID: fixture.tabID),
                .blocked(message: compactionRefusal)
            )

            // The second command holds neither a run nor a ticket while it resumes, so teardown
            // would not wait for it. It fails with the same request error once it gets there.
            resumeHold.release()
            try await eventually {
                fixture.errorTexts.filter { $0 == "Codex context compaction failed: compaction request failed" }.count == 2
            }
        }

        /// A `/compact` acts only on the chat that accepted it. When another chat is put on the session
        /// while the command waits for Codex, and that chat accepts its own `/compact`, the first
        /// command compacts nothing and reports nothing, and the other chat's command keeps refusing
        /// messages until it runs.
        func testCompactionWhoseChatChangedWhileItWaitedLeavesTheOtherChatAlone() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            session.codexConversationID = "startup-ticket-test"
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            let firstResume = StartupTestHeldGate()
            let otherChatHydration = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(contentsOf: [firstResume, otherChatHydration])
            fixture.controller.startupHook = { _ in await firstResume.wait() }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { firstResume.isWaiting }

            session.testInstallPersistentSessionBinding(sessionID: UUID())
            session.hasLoadedPersistedState = false
            session.persistedLoadTask = Task { @MainActor in
                await otherChatHydration.wait()
                session.hasLoadedPersistedState = true
            }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )

            // The first command's startup ends with its startup claim, after which it returns.
            firstResume.release()
            let coordinator = fixture.viewModel.test_codexCoordinator
            try await eventually { coordinator.nativeSlashCommandAvailabilityMessage(.compact, session: session) == nil }
            XCTAssertEqual(fixture.controller.compactCallCount, 0, "the first command compacted the other chat")
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "sent while the other chat's /compact waits", tabID: fixture.tabID),
                .blocked(message: compactionRefusal)
            )

            otherChatHydration.release()
            try await eventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
            XCTAssertEqual(fixture.controller.compactCallCount, 1)
            XCTAssertEqual(
                session.items.filter { $0.kind == .system || $0.kind == .error }.map(\.text),
                ["Requested Codex context compaction."]
            )
        }

        /// While `/compact` waits for Codex to resume the chat, its tab doesn't take another saved chat,
        /// as it doesn't during a run, because the command and the thread it resumes belong to the chat
        /// that accepted it. Once the compaction has ended, the tab takes the other chat, and while it
        /// does, it accepts no `/compact` for the chat it leaves. The other chat never reached Codex, so
        /// its own `/compact` is refused.
        func testTabKeepsItsChatWhileItsCompactionWaitsForCodex() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let viewModel = fixture.viewModel
            session.codexConversationID = "startup-ticket-test"
            let chat = UUID()
            session.testInstallPersistentSessionBinding(sessionID: chat)
            let resume = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(resume)
            fixture.controller.startupHook = { _ in await resume.wait() }
            XCTAssertEqual(viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID), .submittedControlPlaneCommand)
            try await eventually { resume.isWaiting }

            let otherChat = UUID()
            let workspace = WorkspaceModel(name: "Compaction", repoPaths: [], customStoragePath: storageRoot)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: otherChat,
                    workspaceID: workspace.id,
                    name: "Never reached Codex",
                    transcript: AgentTranscriptIO.buildTranscript(
                        from: [.user("task", sequenceIndex: 0)],
                        terminalState: .failed,
                        nextSequenceIndex: 1,
                        policy: .liveSession(hidePendingQuestionToolCall: false)
                    ),
                    agentKind: AgentProviderKind.codexExec.rawValue,
                    lastRunState: "failed"
                ),
                for: workspace
            )
            let routed = await viewModel.activateRoutedAgentSession(
                tabID: fixture.tabID,
                sessionID: otherChat,
                workspace: workspace
            )
            XCTAssertEqual(routed, .blockedByActiveDifferentSession)
            do {
                _ = try await viewModel.test_rebindPersistentSession(otherChat, to: session)
                XCTFail("the tab took another chat while its /compact waited")
            } catch {
                XCTAssertEqual(error as? AgentModeViewModel.PersistentBindingMutationError, .blockedByOwnership)
            }
            XCTAssertEqual(session.activeAgentSessionID, chat)

            resume.release()
            try await eventually { fixture.controller.compactCallCount == 1 && session.runState.isActive }
            try await fixture.completeActiveTurn(turnID: "compaction-turn")
            try await fixture.awaitCompletedTurn()
            let startsBefore = fixture.controller.startOrResumeCount
            let transition = session.beginPersistentBindingTransition()
            let during = viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID)
            guard case .blocked = during else {
                return XCTFail("a tab that was changing chats accepted /compact: \(during)")
            }
            XCTAssertEqual(fixture.controller.startOrResumeCount, startsBefore)
            session.finishPersistentBindingTransition(generation: transition)

            let opened = await viewModel.activateRoutedAgentSession(
                tabID: fixture.tabID,
                sessionID: otherChat,
                workspace: workspace
            )
            XCTAssertEqual(opened, .ready)
            XCTAssertEqual(session.activeAgentSessionID, otherChat)
            XCTAssertTrue(session.hasLoadedPersistedState)
            XCTAssertEqual(
                viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .blocked(message: "Start a Codex conversation before using /compact.")
            )
            XCTAssertEqual(fixture.controller.compactCallCount, 1, "the other chat compacted the first chat's thread")
        }

        /// A tab that asks for a chat whose `/compact` still waits for Codex in another tab is refused,
        /// and the compaction begins, also when Codex gets ready while the change is being decided.
        func testRefusedChangeOfChatLeavesAWaitingCompactionAlone() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let otherTab = installOtherTab(besideChatOf: fixture)
            let resume = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(resume)
            fixture.controller.startupHook = { _ in await resume.wait() }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { resume.isWaiting }
            fixture.viewModel.test_beforeRebindDecision = {
                resume.release()
                _ = await startupTestWaitBounded { session.runState.isActive || !session.isCodexCompactionInFlight }
            }

            await assertOtherTabCannotTakeTheChat(of: fixture, otherTab: otherTab)

            resume.release()
            try await eventually { fixture.controller.compactCallCount == 1 && session.runState.isActive }
        }

        /// A tab that asks for a chat that is compacting in another tab is refused, and the refusal
        /// changes nothing there: the end of the compaction and Stop both reopen the chat, which then
        /// takes a message and can move.
        func testRefusedChangeOfChatLeavesARunningCompactionAlone() async throws {
            enum Ending: CaseIterable {
                case completed
                case stopped
            }
            for ending in Ending.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                let viewModel = fixture.viewModel
                let otherTab = installOtherTab(besideChatOf: fixture)
                let chat = try XCTUnwrap(session.activeAgentSessionID)
                XCTAssertEqual(viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID), .submittedControlPlaneCommand)
                try await eventually { fixture.controller.compactCallCount == 1 && session.runState.isActive }

                await assertOtherTabCannotTakeTheChat(of: fixture, otherTab: otherTab)

                switch ending {
                case .completed:
                    try await fixture.completeActiveTurn(turnID: "compaction-turn")
                case .stopped:
                    try await settleWithin(on: fixture) { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                }
                try await eventually {
                    !session.runState.isActive && session.activeRunOwnership == nil && !session.terminalCommitInProgress
                }
                XCTAssertEqual(session.runState, ending == .completed ? .completed : .cancelled)
                _ = try fixture.submit("after the compaction")
                try await eventually { fixture.controller.startUserTurnTexts == ["after the compaction"] }
                try await fixture.completeActiveTurn(turnID: "next-turn")
                try await fixture.awaitCompletedTurn()
                let binding = try await viewModel.test_rebindPersistentSession(chat, to: otherTab)
                XCTAssertEqual(binding.sessionID, chat, "\(ending)")
                XCTAssertNil(session.activeAgentSessionID, "\(ending)")
            }
        }

        /// Gives the fixture's session a saved Codex chat and installs an idle second tab with its own.
        private func installOtherTab(besideChatOf fixture: Fixture) -> AgentModeViewModel.TabSession {
            fixture.session.codexConversationID = "startup-ticket-test"
            fixture.session.testInstallPersistentSessionBinding(sessionID: UUID())
            let otherTab = startupTestCodexSession()
            otherTab.testInstallPersistentSessionBinding(sessionID: UUID())
            fixture.viewModel.test_installLiveSession(otherTab)
            return otherTab
        }

        private func assertOtherTabCannotTakeTheChat(
            of fixture: Fixture,
            otherTab: AgentModeViewModel.TabSession,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            do {
                let chat = try XCTUnwrap(fixture.session.activeAgentSessionID, file: file, line: line)
                _ = try await fixture.viewModel.test_rebindPersistentSession(chat, to: otherTab)
                XCTFail("the other tab took the chat", file: file, line: line)
            } catch {
                XCTAssertEqual(
                    error as? AgentModeViewModel.PersistentBindingMutationError,
                    .blockedByOwnership,
                    file: file,
                    line: line
                )
            }
        }

        /// A tab whose change of chat is given up keeps its chat, so it also keeps the worktree roots
        /// loaded for that chat. They are released once the tab has taken the other chat, unless another
        /// tab has the first chat by then.
        func testTabKeepsItsWorktreeRootsUntilItTakesAnotherChat() async throws {
            let store = WorkspaceFileContextStore()
            let fixture = makeFixture(workspaceFileContextStore: store)
            let session = fixture.session
            let viewModel = fixture.viewModel
            let project = storageRoot.appendingPathComponent("Project", isDirectory: true)
            let worktree = storageRoot.appendingPathComponent("ProjectWorktree", isDirectory: true)
            for directory in [project, worktree] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let root = try await store.loadRoot(path: project.path)
            fixture.cleanup.afterStartsSettle.append { await store.unloadRoot(id: root.id) }
            let chat = UUID()
            session.testInstallPersistentSessionBinding(sessionID: chat)
            let projection = await WorkspaceRootBindingProjectionMaterializer(store: store).materialize(
                sessionID: chat,
                bindings: [AgentSessionWorktreeBinding(
                    id: "binding",
                    repositoryID: "repository",
                    repoKey: "repository",
                    logicalRootPath: root.standardizedFullPath,
                    logicalRootName: root.name,
                    worktreeID: "worktree",
                    worktreeRootPath: worktree.path,
                    source: "test"
                )]
            )
            XCTAssertEqual(projection?.isFullyMaterialized, true)

            viewModel.test_beforeRebindDecision = {
                let laterChange = session.beginPersistentBindingTransition()
                session.finishPersistentBindingTransition(generation: laterChange)
            }
            do {
                _ = try await viewModel.test_rebindPersistentSession(UUID(), to: session)
                XCTFail("a replaced change of chat took the tab")
            } catch {
                XCTAssertEqual(error as? AgentModeViewModel.PersistentBindingMutationError, .staleTransition)
            }
            XCTAssertEqual(session.activeAgentSessionID, chat)
            let kept = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(kept.installedOwnerCount, 1, "the tab lost its chat's worktree roots")

            // Another tab that takes the chat right after the change keeps the roots, too.
            viewModel.test_beforeRebindDecision = nil
            let rootsDecision = StartupTestCompletionFlag()
            viewModel.test_afterReplacedChatRootsDecision = { rootsDecision.value = true }
            _ = try await viewModel.test_rebindPersistentSession(UUID(), to: session)
            let otherTab = startupTestCodexSession()
            otherTab.testInstallPersistentSessionBinding(sessionID: chat)
            viewModel.test_installLiveSession(otherTab)
            try await eventually { rootsDecision.value }
            let reopened = await store.sessionWorktreeOwnershipDebugSnapshotForTesting()
            XCTAssertEqual(reopened.installedOwnerCount, 1, "the other tab lost the worktree roots of the chat it took")

            _ = try await viewModel.test_rebindPersistentSession(UUID(), to: otherTab)
            try await eventually {
                await store.sessionWorktreeOwnershipDebugSnapshotForTesting().installedOwnerCount == 0
            }
        }

        /// A tab that is taking a chat from another tab gives up when a later change of chat replaced
        /// this one during its last wait. The other tab keeps its chat meanwhile. When the later change
        /// failed too, both tabs stay as they were, and a `/compact` accepted since runs in its chat.
        func testChangeOfChatThatWasReplacedLeavesTheTabItsChat() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let viewModel = fixture.viewModel
            session.codexConversationID = "startup-ticket-test"
            let chat = UUID()
            session.testInstallPersistentSessionBinding(sessionID: chat)
            let otherChat = UUID()
            let otherTab = startupTestCodexSession()
            otherTab.testInstallPersistentSessionBinding(sessionID: otherChat)
            viewModel.test_installLiveSession(otherTab)
            viewModel.test_beforeRebindDecision = { [weak viewModel, tabID = fixture.tabID] in
                XCTAssertEqual(otherTab.activeAgentSessionID, otherChat, "the other tab lost its chat during the wait")
                let laterChange = session.beginPersistentBindingTransition()
                session.finishPersistentBindingTransition(generation: laterChange)
                XCTAssertEqual(viewModel?.submitUserTurn(text: "/compact", tabID: tabID), .submittedControlPlaneCommand)
            }
            do {
                _ = try await viewModel.test_rebindPersistentSession(otherChat, to: session)
                XCTFail("a replaced change of chat took the tab")
            } catch {
                XCTAssertEqual(error as? AgentModeViewModel.PersistentBindingMutationError, .staleTransition)
            }
            XCTAssertEqual(session.activeAgentSessionID, chat)
            XCTAssertEqual(otherTab.activeAgentSessionID, otherChat)
            try await eventually { fixture.controller.compactCallCount == 1 }
        }

        /// A `/compact` whose tab got another session object while it waited for Codex, as closing and
        /// reopening the tab does, compacts nothing and begins no attempt on the object it left.
        func testCompactionWhoseTabGotAnotherSessionWhileItWaitedDoesNothing() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            session.codexConversationID = "startup-ticket-test"
            let resume = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(resume)
            fixture.controller.startupHook = { _ in await resume.wait() }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { resume.isWaiting }
            fixture.viewModel.test_installLiveSession(startupTestCodexSession(tabID: fixture.tabID))

            resume.release()

            // The accepted command's record is released when the command returns.
            try await eventually { !session.isCodexCompactionInFlight || session.runState.isActive }
            XCTAssertEqual(fixture.controller.compactCallCount, 0)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertFalse(session.runState.isActive)
        }

        /// `/compact` sent by an agent waits for a start that is still loading its chat, because that
        /// start was accepted first and passes no further admission.
        func testCompactWaitsForAStartThatIsLoadingItsChat() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            session.codexConversationID = "startup-ticket-test"
            try await fixture.activateMCPControl()
            let hydration = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(hydration)
            session.hasLoadedPersistedState = false
            session.persistedLoadTask = Task { @MainActor in
                await hydration.wait()
                session.hasLoadedPersistedState = true
            }
            let first = try fixture.submit("first")

            XCTAssertEqual(
                fixture.submitAsMCPDispatch("/compact"),
                .blocked(message: CodexAgentModeCoordinator.compactDuringTurnMessage)
            )

            hydration.release()
            try await startupTestJoin(first.task)
            try await eventually { fixture.controller.startUserTurnTexts == ["first"] }
            XCTAssertEqual(fixture.controller.compactCallCount, 0)
        }

        /// `/compact` waits for a message that was accepted during a turn and still holds its
        /// dispatch ticket when that turn ends, because the compaction would never run it. The
        /// message then reaches Codex once, and a `/compact` sent right after its turn ends is
        /// accepted, because a turn's end leaves no ticket behind.
        func testCompactWaitsForAMessageHoldingItsDispatchTicket() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let coordinator = fixture.viewModel.test_codexCoordinator
            try await fixture.activateMCPControl(startPending: false)
            let first = try fixture.submit("first")
            try await startupTestJoin(first.task)
            await coordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "turn-1"),
                session: session,
                sourceController: fixture.controller
            )

            // The steer holds its ticket until its dispatch is authorized.
            let authorization = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(authorization)
            fixture.viewModel.test_afterMCPDispatchSubmission = { await authorization.wait() }
            let steer = WaitOutcome()
            let viewModel = fixture.viewModel
            let sessionID = fixture.sessionID
            let steerTask = Task { @MainActor in
                do {
                    _ = try await viewModel.mcpDispatchInstruction(
                        sessionID: sessionID,
                        text: "follow-up",
                        allowStartingRun: false
                    )
                } catch {
                    steer.error = error
                }
                steer.finished = true
            }
            fixture.cleanup.join(steerTask)
            try await eventually { authorization.isWaiting }
            fixture.viewModel.test_afterMCPDispatchSubmission = nil
            await coordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-1", status: .completed),
                session: session,
                sourceController: fixture.controller
            )
            try await fixture.awaitCompletedTurn()

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .blocked(message: CodexAgentModeCoordinator.compactDuringTurnMessage)
            )

            authorization.release()
            try await eventually { steer.finished }
            XCTAssertNil(steer.error)
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first", "follow-up"])
            XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
            try await fixture.completeActiveTurn(turnID: "turn-2")
            try await fixture.awaitCompletedTurn()
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
        }

        private func holdPublicationWithQueuedFollowUp(
            on fixture: Fixture,
            image: AgentImageAttachment? = nil,
            sentBy steer: (() async -> Void)? = nil
        ) async throws -> StartupTestHeldGate {
            let session = fixture.session
            let coordinator = fixture.viewModel.test_codexCoordinator
            try await queueFollowUp(behindTurn: "turn-1", on: fixture, image: image, sentBy: steer)
            let publication = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(publication)
            fixture.viewModel.test_beforeTerminalPublication = { [weak viewModel = fixture.viewModel] in
                viewModel?.test_beforeTerminalPublication = nil
                await publication.wait()
            }
            let completion = Task { @MainActor in
                await coordinator.test_handleCodexNativeEvent(
                    .turnCompleted(turnID: "turn-1", status: .completed),
                    session: session,
                    sourceController: fixture.controller
                )
            }
            fixture.cleanup.join(completion)
            try await eventually { publication.isWaiting }
            XCTAssertFalse(session.runState.isActive)
            XCTAssertFalse(session.codexFallbackQueue.isEmpty)
            return publication
        }

        func testSwitchCountsAndReturnsTheQueuedCodexFollowUpWhileTheTurnPublishes() async throws {
            let fixture = makeFixture()
            let publication = try await holdPublicationWithQueuedFollowUp(on: fixture)
            let provider = AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: fixture.viewModel)
            XCTAssertEqual(
                provider.switchSessionItems().map { $0.formattedCount() },
                ["1 active agent session"],
                "A queued Codex follow-up must count while the result is being published"
            )

            try await settleWithin(on: fixture) { await provider.cancelSwitchSessions() }
            XCTAssertEqual(fixture.session.draftText, "queued follow-up", "The switch must return the queued message")
            publication.release()
            try await eventually { !fixture.session.terminalCommitInProgress }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
        }

        /// `/compact` waits for a follow-up that is queued behind a finished turn whose result is
        /// still being published, also once the pending-start flag stopped masking that gap,
        /// because a compaction would strand the follow-up. The follow-up then reaches Codex once.
        /// `/compact` is accepted when the follow-up's turn has ended and its request has returned, also
        /// when the turn's events carry no ID. Until the request returns, its failure would end the
        /// run that is current then. Afterward the idle chat's Codex process can be stopped, too.
        func testCompactWaitsForAQueuedFollowUp() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let coordinator = fixture.viewModel.test_codexCoordinator
            let publication = try await holdPublicationWithQueuedFollowUp(on: fixture)
            session.mcpFollowUpRunPendingUpdatedAt = Date().addingTimeInterval(-20)

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .blocked(message: CodexAgentModeCoordinator.compactDuringTurnMessage)
            )

            let request = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(request)
            fixture.controller.startUserTurnHold = request
            publication.release()
            try await eventually { request.isWaiting }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first", "queued follow-up"])
            XCTAssertEqual(fixture.controller.compactCallCount, 0)

            for event: CodexNativeSessionController.Event in [
                .turnStarted(turnID: nil),
                .turnCompleted(turnID: nil, status: .completed)
            ] {
                await coordinator.test_handleCodexNativeEvent(event, session: session, sourceController: fixture.controller)
            }
            try await fixture.awaitCompletedTurn()
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .blocked(message: CodexAgentModeCoordinator.compactDuringTurnMessage)
            )
            request.release()
            try await eventually { !session.hasCodexSendInFlight }
            XCTAssertFalse(coordinator.hasCodexWorkInFlight(for: session), "the idle chat can't be stopped")
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
        }

        /// A message sent after Codex accepted a turn and before it reports the turn's start is queued
        /// behind that turn. It reaches Codex once when the turn completes. When the turn's events carry
        /// no ID, nothing can hand the message on, so it returns to the composer. Either way `/compact`
        /// is accepted afterward.
        func testFollowUpSentBeforeItsTurnStartsIsDeliveredOrReturned() async throws {
            for turnID in ["turn-1", nil] {
                let label = turnID ?? "no ID"
                let fixture = makeFixture()
                let session = fixture.session
                let coordinator = fixture.viewModel.test_codexCoordinator
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "follow-up", tabID: fixture.tabID), .submitted)
                try await eventually {
                    session.codexFallbackQueue.map(\.draftText) == ["follow-up"]
                        && !session.codexDispatchSerialGate.hasOutstandingTicket
                }

                for event: CodexNativeSessionController.Event in [
                    .turnStarted(turnID: turnID),
                    .turnCompleted(turnID: turnID, status: .completed)
                ] {
                    await coordinator.test_handleCodexNativeEvent(event, session: session, sourceController: fixture.controller)
                }

                if turnID == nil {
                    try await fixture.awaitCompletedTurn()
                    XCTAssertEqual(fixture.viewModel.retrieveDraftText(for: fixture.tabID), "follow-up", label)
                    XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text.contains("follow-up") }, label)
                } else {
                    try await eventually { fixture.controller.startUserTurnTexts == ["first", "follow-up"] }
                    try await fixture.completeActiveTurn(turnID: "turn-2")
                    try await fixture.awaitCompletedTurn()
                    XCTAssertEqual(fixture.viewModel.retrieveDraftText(for: fixture.tabID), "", label)
                }
                XCTAssertTrue(session.codexFallbackQueue.isEmpty, label)
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand,
                    label
                )
                try await eventually { fixture.controller.compactCallCount == 1 }
                XCTAssertEqual(fixture.controller.startUserTurnTexts.count, turnID == nil ? 1 : 2, label)
            }
        }

        /// A follow-up queued behind another one, before that one's turn starts, returns to the composer
        /// when that turn's events carry no ID. The one that was sent isn't sent again or reported as
        /// cancelled, and nothing stays behind that would block `/compact` or keep the idle chat busy.
        func testFollowUpQueuedBehindAnotherReturnsWhenThatOnesTurnHasNoID() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            showTab(of: fixture)
            let first = try fixture.submit("first")
            try await startupTestJoin(first.task)
            try await queueTypedFollowUp("second", on: fixture)
            try await fixture.completeActiveTurn(turnID: "turn-1")
            try await eventually {
                fixture.controller.startUserTurnTexts == ["first", "second"]
                    && session.codexFallbackDispatchInFlight?.state == .awaitingLifecycleStart
            }
            try await queueTypedFollowUp("third", on: fixture)

            try await completeTurnWithoutID(on: fixture)
            try await fixture.awaitCompletedTurn()

            XCTAssertEqual(fixture.viewModel.retrieveDraftText(for: fixture.tabID), "third")
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertNil(session.codexFallbackDispatchInFlight)
            XCTAssertEqual(fixture.errorTexts, [])
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { fixture.controller.compactCallCount == 1 }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first", "second"])
        }

        /// Queued follow-ups that return to the composer do so in one step, in the order they were sent,
        /// above what was typed since. Their attachments come back beside newer ones, also in what the
        /// tab on screen shows. The composer shows the reason, also for a follow-up that had only an
        /// attachment. A tab in the background keeps the reason in its chat, once.
        func testReturnedFollowUpsKeepNewerTypingAndTheirAttachments() async throws {
            enum Return: CaseIterable {
                case tabOnScreen
                case tabInBackground
                case attachmentOnly
            }
            let queuedImage = AgentImageAttachment(source: .url("https://example.invalid/queued.png"))
            let stagedImage = AgentImageAttachment(source: .url("https://example.invalid/staged.png"))
            var reasonOnScreen: String?
            for testCase in Return.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                let viewModel = fixture.viewModel
                let otherTab = startupTestCodexSession()
                viewModel.test_installLiveSession(otherTab)
                showTab(of: fixture)
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                let texts = testCase == .attachmentOnly ? [""] : ["second", "third"]
                session.pendingImageAttachments = [queuedImage]
                for text in texts {
                    try await queueTypedFollowUp(text, on: fixture)
                }
                XCTAssertEqual(session.pendingImageAttachments, [], "\(testCase)")
                viewModel.storeDraftText(for: fixture.tabID, "typed since")
                session.pendingImageAttachments = [stagedImage]
                if testCase == .tabInBackground {
                    viewModel.test_setCurrentTabIDOverride(otherTab.tabID)
                }

                try await completeTurnWithoutID(on: fixture)
                try await fixture.awaitCompletedTurn()

                let draft = (texts.filter { !$0.isEmpty } + ["typed since"]).joined(separator: "\n")
                XCTAssertEqual(viewModel.retrieveDraftText(for: fixture.tabID), draft, "\(testCase)")
                XCTAssertEqual(session.pendingImageAttachments, [queuedImage, stagedImage], "\(testCase)")
                if testCase == .tabInBackground {
                    XCTAssertNil(viewModel.draftRestorationEvent, "\(testCase)")
                    XCTAssertEqual(fixture.errorTexts, try [XCTUnwrap(reasonOnScreen)], "\(testCase)")
                } else {
                    let event = try XCTUnwrap(viewModel.draftRestorationEvent, "\(testCase)")
                    XCTAssertEqual(event.tabID, fixture.tabID, "\(testCase)")
                    XCTAssertEqual(event.text, draft, "\(testCase)")
                    XCTAssertFalse(event.message.isEmpty, "\(testCase)")
                    XCTAssertEqual(fixture.errorTexts, [], "\(testCase)")
                    reasonOnScreen = event.message
                }
                XCTAssertTrue(otherTab.items.isEmpty && otherTab.draftText.isEmpty, "\(testCase)")
                if testCase != .tabInBackground {
                    XCTAssertEqual(viewModel.pendingImageAttachments, [queuedImage, stagedImage], "\(testCase)")
                }
            }
        }

        /// Two turns in a row each return a follow-up. The editor receives only the second return, or
        /// leaves the tab before the first arrives and gets both late. Either way each text is there
        /// once, above what was typed.
        func testReturnedFollowUpsAreThereOnceWhenTheEditorReceivesThemLate() async throws {
            for leavesTheTab in [false, true] {
                let label = leavesTheTab ? "leaves the tab" : "receives only the last"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                showTab(of: fixture)
                for (message, followUp) in [("first", "second"), ("next", "third")] {
                    let ticket = try fixture.submit(message)
                    try await startupTestJoin(ticket.task)
                    try await queueTypedFollowUp(followUp, on: fixture)
                    if followUp == "second" {
                        viewModel.storeEditorDraftText(for: fixture.tabID, "typed since")
                    }
                    try await completeTurnWithoutID(on: fixture)
                    try await eventually {
                        !fixture.session.runState.isActive
                            && viewModel.retrieveDraftText(for: fixture.tabID).hasPrefix(followUp)
                    }
                    if leavesTheTab {
                        // The departing editor stores what it still holds.
                        viewModel.storeEditorDraftText(for: fixture.tabID, "typed since")
                    }
                }

                var shown = viewModel.mergeDraftForEditor(
                    tabID: fixture.tabID,
                    editorText: leavesTheTab ? nil : "typed since"
                )
                XCTAssertEqual(shown, "third\nsecond\ntyped since", label)
                shown = viewModel.mergeDraftForEditor(tabID: fixture.tabID, editorText: shown)
                XCTAssertEqual(shown, "third\nsecond\ntyped since", label)
            }
        }

        /// An agent whose `steer` was acknowledged as queued learns that it was never sent. The run it
        /// waited behind reports a failure that has the message, although its own turn completed. That
        /// also holds when Codex's report of that turn was missed and the watchdog, after a reconnect that
        /// gave up the queue, finds the turn completed.
        func testQueuedSteerThatIsNeverSentFailsTheRunItWaitedBehind() async throws {
            enum OwnerTurn: CaseIterable {
                case endsWithoutID
                case endIsMissed
            }
            for ownerTurn in OwnerTurn.allCases {
                let fixture = makeFixture(
                    codexStallWatchdogPollIntervalNanos: 10_000_000,
                    codexStallWatchdogProbeThreshold: 60,
                    codexStallWatchdogRecoveryThreshold: 60
                )
                let session = fixture.session
                let recorder = StartupTestPublicationRecorder()
                recorder.install(on: fixture.viewModel)
                try await fixture.activateMCPControl(startPending: false)
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                let dispatch = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "steered follow-up",
                    allowStartingRun: false
                )
                XCTAssertEqual(dispatch, .queuedFollowUp, "\(ownerTurn)")

                switch ownerTurn {
                case .endsWithoutID:
                    try await completeTurnWithoutID(on: fixture)
                case .endIsMissed:
                    await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        .turnStarted(turnID: "turn-1"),
                        session: session,
                        sourceController: fixture.controller
                    )
                    fixture.controller.snapshotLatestTurnStatus = .completed
                    fixture.controller.snapshotLatestTerminalTurnID = "turn-1"
                    try await startupTestLetWatchdogRecover(session)
                }
                try await eventually { recorder.revisions.count == 1 && !session.terminalCommitInProgress }

                XCTAssertEqual(recorder.revisions.first?.terminalState, .failed, "\(ownerTurn)")
                let result = try XCTUnwrap(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID))
                XCTAssertEqual(result.status, .failed, "\(ownerTurn)")
                XCTAssertTrue(
                    result.statusText?.contains("steered follow-up") == true,
                    "\(ownerTurn): \(result.statusText ?? "nil")"
                )
                XCTAssertEqual(fixture.errorTexts.count, 1, "\(ownerTurn)")
                XCTAssertEqual(fixture.viewModel.retrieveDraftText(for: fixture.tabID), "", "\(ownerTurn)")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"], "\(ownerTurn)")
            }
        }

        /// Makes the fixture's tab the one on screen.
        private func showTab(of fixture: Fixture) {
            let viewModel = fixture.viewModel
            viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel] in viewModel?.test_setCurrentTabIDOverride(nil) }
        }

        /// Sends a typed message before Codex reports the start of the turn it accepted last, so the
        /// message is queued.
        private func queueTypedFollowUp(_ text: String, on fixture: Fixture) async throws {
            let session = fixture.session
            let queued = session.codexFallbackQueue.count
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: text, tabID: fixture.tabID), .submitted)
            try await eventually {
                session.codexFallbackQueue.count == queued + 1 && !session.codexDispatchSerialGate.hasOutstandingTicket
            }
        }

        /// Starts and completes the turn that Codex accepted last, in events that carry no ID.
        private func completeTurnWithoutID(on fixture: Fixture) async throws {
            for event: CodexNativeSessionController.Event in [
                .turnStarted(turnID: nil),
                .turnCompleted(turnID: nil, status: .completed)
            ] {
                await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                    event,
                    session: fixture.session,
                    sourceController: fixture.controller
                )
            }
        }

        /// A queued follow-up whose turn was interrupted is given up with that turn. When its request
        /// fails later, a `/compact` that started since keeps running and refusing messages.
        func testLateFailureOfAnInterruptedFollowUpLeavesTheCompactionAlone() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let coordinator = fixture.viewModel.test_codexCoordinator
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            let request = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(request)
            fixture.controller.startUserTurnHold = request
            fixture.controller.startUserTurnError = CancellationError()
            let completion = Task { @MainActor in
                await coordinator.test_handleCodexNativeEvent(
                    .turnCompleted(turnID: "turn-1", status: .completed),
                    session: session,
                    sourceController: fixture.controller
                )
            }
            fixture.cleanup.join(completion)
            try await eventually { request.isWaiting }
            for event: CodexNativeSessionController.Event in [
                .turnStarted(turnID: "turn-2"),
                .turnCompleted(turnID: "turn-2", status: .interrupted)
            ] {
                await coordinator.test_handleCodexNativeEvent(event, session: session, sourceController: fixture.controller)
            }
            try await eventually { !session.runState.isActive && session.activeRunOwnership == nil }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { fixture.controller.compactCallCount == 1 && session.runState.isActive }

            request.release()
            // The failure is handled in the same main-actor step that throws it.
            try await eventually { fixture.controller.failedStartUserTurnCount == 1 }

            XCTAssertTrue(session.runState.isActive, "the late failure ended the compaction")
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "sent while Codex compacts", tabID: fixture.tabID),
                .blocked(message: compactionRefusal)
            )
        }

        private func steeringFixture(gatedReadinessCalls: Set<Int> = [], mcpControlled: Bool = true) async throws -> Fixture {
            let fixture = makeFixture(gatedReadinessCalls: gatedReadinessCalls)
            if mcpControlled {
                try await fixture.activateMCPControl(startPending: false)
            } else {
                fixture.session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
            }
            let first = try fixture.submit("first")
            try await startupTestJoin(first.task)
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller
            )
            return fixture
        }

        private var mismatch: CodexTurnSteerError {
            .expectedTurnMismatch(
                expectedTurnID: "turn-1", actualTurnID: "second",
                failure: .init(method: "turn/steer", code: nil, message: "turn changed", data: nil)
            )
        }

        private var turnIsNotSteerable: CodexTurnSteerError {
            .activeTurnNotSteerable(
                turnKind: "review",
                failure: .init(method: "turn/steer", code: nil, message: "turn is not steerable", data: nil)
            )
        }

        private func stagedImage() throws -> AgentAttachmentStore.ImportResult {
            let file = storageRoot.appendingPathComponent("upload.png")
            try Data([1]).write(to: file)
            return try AgentAttachmentStore().importImageFile(sourceURL: file, workspaceDirectory: storageRoot)
        }

        func testCodexRetryReceiptKeepsTheMessageWhenPreparationFailsOrTheTurnChanges() async throws {
            for (accepted, completes) in [("second", false), ("third", true)] {
                let fixture = try await steeringFixture()
                let upload = try stagedImage()
                fixture.session.pendingImageAttachments = [upload.attachment]
                var targets: [String] = []
                fixture.controller.steer = { [mismatch] target, images in
                    targets.append(target)
                    XCTAssertEqual(images, [upload.attachment])
                    if target == "turn-1" {
                        throw mismatch
                    }
                    return accepted
                }
                fixture.controller.prepareMismatch = { prior, next in
                    XCTAssertEqual([prior, next], ["turn-1", accepted])
                    return false
                }
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "retry", tabID: fixture.tabID), .submitted)
                try await eventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
                XCTAssertEqual(targets, ["turn-1", "second"])
                let texts = fixture.controller.steerUserTurnTexts
                XCTAssertEqual(texts.first, texts.last)
                XCTAssertEqual(fixture.session.codexPendingSteerLifecycleReconciliation?.acceptedDispatchTurnID, accepted)
                if completes {
                    await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        .turnCompleted(turnID: accepted, status: .completed), session: fixture.session, sourceController: fixture.controller
                    )
                    XCTAssertEqual(fixture.session.runState, .completed)
                } else {
                    await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                }
                XCTAssertEqual(fixture.session.items.filter { $0.kind == .user && $0.text == "retry" }.count, 1)
                XCTAssertEqual(fixture.session.draftText, "")
                XCTAssertEqual(fixture.session.pendingImageAttachments, [])
                XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path))
            }
        }

        func testCodexRetryCanReturnToTheOriginalTurnAfterTheSecondStarts() async throws {
            let fixture = try await steeringFixture()
            let coordinator = fixture.viewModel.test_codexCoordinator
            let session = fixture.session
            let controller = fixture.controller
            controller.steer = { [mismatch, unowned controller] target, _ in
                if target == "turn-1" {
                    throw mismatch
                }
                await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: target), session: session, sourceController: controller)
                return "turn-1"
            }
            let result = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "retry", allowStartingRun: false)
            XCTAssertEqual(result, .dispatchedCodexTurn)
            await coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "turn-1", status: .completed), session: session, sourceController: controller)
            XCTAssertEqual(session.runState, .completed)
            controller.steer = nil
        }

        func testCodexAcknowledgesTheReceiptBeforePreparingTheTurn() async throws {
            let fixture = try await steeringFixture()
            let hold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(hold)
            fixture.controller.steer = { _, _ in "second" }
            fixture.controller.prepareMismatch = { _, _ in
                await hold.wait()
                return true
            }
            var acknowledged = false
            let send = Task { @MainActor in
                let result = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "steer", allowStartingRun: false)
                acknowledged = result == .dispatchedCodexTurn
            }
            defer { hold.release() }
            try await eventually { hold.isWaiting && acknowledged }
            try await send.value
            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            let session = fixture.session
            let successor = session.beginRunAttempt(source: "successor")
            defer { session.endRunAttempt(ifCurrent: successor, source: "cleanup") }
            session.pendingHandoff.payload = "next"
            session.pendingHandoff.isStagedForSend = true
            session.runningStatusText = "next"
            hold.release()
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(session.pendingHandoff.payload, "next")
            XCTAssertEqual(session.runningStatusText, "next")
        }

        func testCodexQueuesTheSecondRefusal() async throws {
            let fixture = try await steeringFixture()
            fixture.controller.steer = { [mismatch] target, _ in
                if target == "turn-1" {
                    throw mismatch
                }
                throw CodexTurnSteerError.activeTurnNotSteerable(turnKind: "review", failure: .init(method: "turn/steer", code: nil, message: "review", data: nil))
            }
            let result = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "retry", allowStartingRun: false)
            XCTAssertEqual(result, .queuedFollowUp)
            XCTAssertEqual(fixture.controller.steerUserTurnTexts.count, 2)
            guard case .activeTurnNotSteerable = fixture.session.codexFallbackQueue.first?.fallbackReason else {
                return XCTFail("The queue lost the retry refusal")
            }
        }

        func testCodexRetryWithoutAnActiveTurnChecksForIdleDelivery() async throws {
            let fixture = try await steeringFixture()
            let reads = fixture.controller.snapshotReadCount
            fixture.controller.steer = { [mismatch] target, _ in
                if target == "turn-1" {
                    throw mismatch
                }
                throw CodexTurnSteerError.noActiveTurn(.init(method: "turn/steer", code: nil, message: "idle", data: nil))
            }
            let result = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "retry", allowStartingRun: false)
            XCTAssertEqual(result, .queuedFollowUp)
            try await eventually { fixture.controller.snapshotReadCount > reads }
        }

        func testCodexStopBeforeDispatchRejectsOnlyInTheOriginalChat() async throws {
            for rebound in [false, true] {
                let fixture = makeFixture()
                try await fixture.activateMCPControl(startPending: false)
                let session = fixture.session
                session.beginRunAttempt(source: "hook-review")
                fixture.controller.hookList = { throw CocoaError(.fileReadUnknown) }
                let context = AgentTabSession.CodexFallbackSubmissionContext(
                    delivery: .init(session, viewModel: fixture.viewModel), providerText: "first", images: [],
                    taggedFileAttachments: [], draftText: "first", optimisticUserItemID: nil,
                    origin: .mcp(attemptID: session.codexSteerAckTracker.beginAttempt()), dispatchTicket: nil
                )
                let send = Task { @MainActor in
                    await fixture.viewModel.test_codexCoordinator.sendCodexNativeMessage(
                        session: session, text: "first", attachments: [], fallbackContext: context
                    )
                }
                defer { send.cancel() }
                try await eventually { session.pendingCodexHookReview != nil }
                if rebound {
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                }
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                send.cancel()
                let outcome = await send.value
                if rebound {
                    guard case .stale = outcome else { return XCTFail("Expected stale, got \(outcome)") }
                } else {
                    XCTAssertEqual(outcome, .preDispatchRejected(message: "Codex send was cancelled before provider dispatch."))
                }
                XCTAssertTrue(fixture.controller.startUserTurnTexts.isEmpty)
            }
        }

        func testCodexRebindingDuringReadinessClearsTheUnsentRetry() async throws {
            let fixture = try await steeringFixture()
            let session = fixture.session
            fixture.viewModel.test_codexCoordinator.test_setReadySessionToolTrackingGate {
                await MainActor.run { session.testInstallPersistentSessionBinding(sessionID: UUID()) }
            }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "old chat", tabID: fixture.tabID), .submitted)
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertNil(session.codexPendingAuthRetryTurn)
            XCTAssertTrue(fixture.controller.steerUserTurnTexts.isEmpty)
        }

        func testCodexDoesNotRetryIntoAReboundChat() async throws {
            let fixture = try await steeringFixture()
            let session = fixture.session
            fixture.controller.steer = { [mismatch] target, _ in
                if target == "turn-1" {
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                    throw mismatch
                }
                return target
            }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "refused", tabID: fixture.tabID), .submitted)
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.steerUserTurnTexts.count, 1)
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertEqual(session.draftText, "")
            fixture.controller.steer = nil
        }

        private func saveChat(_ fixture: Fixture) async -> WorkspaceModel {
            var workspace = WorkspaceModel(name: "Refused follow-ups", repoPaths: [])
            workspace.customStoragePath = storageRoot
            fixture.viewModel.test_setPersistenceWorkspace(workspace)
            fixture.viewModel.test_setAgentSessionSaver { session, workspace, count in
                try await AgentSessionDataService.shared.saveAgentSession(
                    session, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
            await fixture.viewModel.flushSave(for: fixture.tabID)
            return workspace
        }

        private func holdSteerAtReadiness(mcpControlled: Bool = true) async throws -> Fixture {
            let fixture = try await steeringFixture(gatedReadinessCalls: [2], mcpControlled: mcpControlled)
            showTab(of: fixture)
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted)
            try await eventually { fixture.readiness.isWaiting(2) }
            return fixture
        }

        func testCodexStopReturnsWaitingDraftsInOrderAndOnlyAFreshSendStarts() async throws {
            let fixture = try await holdSteerAtReadiness()
            let session = fixture.session
            let viewModel = fixture.viewModel
            let target = try XCTUnwrap(viewModel.makeComposerProps().cancelTarget)
            XCTAssertEqual(viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted)
            let workspace = await saveChat(fixture)
            let requests = session.transcript.turns.compactMap(\.request)
            XCTAssertEqual(requests.map(\.text), ["first", "held", "waiting"])
            let original = try XCTUnwrap(requests.first).id

            // Stop before the last submission's task can reach awaitTurn.
            XCTAssertEqual(viewModel.submitUserTurn(text: "last", tabID: fixture.tabID), .submitted)
            viewModel.storeDraftText(for: fixture.tabID, "new typing")
            await viewModel.cancelAgentRun(target: target)
            fixture.readiness.release(2, ready: true)
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(session.draftText, "held\nwaiting\nlast\nnew typing")
            XCTAssertEqual(session.runState, .cancelled)
            await viewModel.flushSave(for: fixture.tabID)
            let reopened = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
            let rows = try XCTUnwrap(reopened).workingSourceItems()
            XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.id), [original])

            XCTAssertEqual(viewModel.submitUserTurn(text: "fresh", tabID: fixture.tabID), .submitted)
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first", "fresh"])
            XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
        }

        func testCodexCancellationByTabIDDoesNotStartAWaitingTurn() async throws {
            let fixture = try await holdSteerAtReadiness()
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted)
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: 2) }

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            fixture.readiness.release(2, ready: true)
            try await eventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
            XCTAssertEqual(fixture.session.runState, .cancelled)
        }

        /// A chat whose turn is running, where the message "held" stays in its preparation until `hold` opens.
        private func steeringFixture(preparing hold: StartupTestHeldGate) async throws -> Fixture {
            let fixture = try await steeringFixture()
            showTab(of: fixture)
            fixture.cleanup.heldGates.append(hold)
            fixture.viewModel.test_beforeStartMessageAugmentation = { text in
                if text == "held" {
                    await hold.wait()
                }
            }
            return fixture
        }

        func testCodexStopReturnsAMessageStillBeingPrepared() async throws {
            let hold = StartupTestHeldGate()
            let fixture = try await steeringFixture(preparing: hold)
            let session = fixture.session
            let viewModel = fixture.viewModel
            let target = try XCTUnwrap(viewModel.makeComposerProps().cancelTarget)
            let upload = try stagedImage()
            let file = AgentTaggedFileAttachment(relativePath: "kept.swift", displayName: "kept.swift")
            session.pendingImageAttachments = [upload.attachment]
            session.pendingTaggedFileAttachments = [file]
            XCTAssertEqual(viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted)
            try await eventually { hold.isWaiting }
            XCTAssertEqual(viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted)
            viewModel.storeDraftText(for: fixture.tabID, "new typing")

            await viewModel.cancelAgentRun(target: target)
            hold.release()
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            XCTAssertEqual(fixture.controller.steerUserTurnTexts, [])
            XCTAssertEqual(session.runState, .cancelled)
            XCTAssertEqual(session.draftText, "held\nwaiting\nnew typing")
            XCTAssertEqual(session.pendingImageAttachments, [upload.attachment])
            XCTAssertEqual(session.pendingTaggedFileAttachments, [file])
            XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["first"])
        }

        func testCodexStopReportsAnAutomatedSteerStillBeingPrepared() async throws {
            let hold = StartupTestHeldGate()
            let fixture = try await steeringFixture(preparing: hold)
            let session = fixture.session
            let tracker = session.codexSteerAckTracker
            let attempt = tracker.beginAttempt()
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "held", tabID: fixture.tabID, codexAttemptID: attempt), .submitted)
            tracker.authorizeDispatch(attemptID: attempt)
            try await eventually { hold.isWaiting }

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            hold.release()
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            XCTAssertEqual(session.draftText, "")
            XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["first"])
            XCTAssertEqual(fixture.errorTexts, ["This message wasn't sent:\nheld"])
        }

        func testCodexMessageBeingPreparedIsSentWhenItsRunEndsWithoutAStop() async throws {
            let hold = StartupTestHeldGate()
            let fixture = try await steeringFixture(preparing: hold)
            let session = fixture.session
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted)
            try await eventually { hold.isWaiting }
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-1", status: .completed), session: session, sourceController: fixture.controller
            )
            XCTAssertEqual(session.runState, .completed)

            hold.release()
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first", "held"])
            XCTAssertEqual(session.draftText, "")
        }

        func testConfirmedCheckoutChangeReturnsAWaitingCodexMessage() async throws {
            // A chat under MCP control can't change its checkout.
            let fixture = try await holdSteerAtReadiness(mcpControlled: false)
            let session = fixture.session
            let worktree = storageRoot.appendingPathComponent("worktree", isDirectory: true)
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            session.worktreeBindings = [AgentSessionWorktreeBinding(
                id: "binding",
                repositoryID: "repo",
                repoKey: "repo",
                logicalRootPath: storageRoot.path,
                worktreeID: "worktree",
                worktreeRootPath: worktree.path,
                source: "test"
            )]
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted)
            try await eventually { session.codexDispatchSerialGate.test_hasWaiter(for: 2) }

            let result = await fixture.viewModel.selectExecutionLocation(.local, for: fixture.tabID, confirmedChange: .activeRunStop)
            fixture.readiness.release(2, ready: true)
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(result, .applied)
            XCTAssertEqual(session.worktreeBindings, [])
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            XCTAssertEqual(session.runState, .cancelled)
            XCTAssertEqual(session.draftText, "held\nwaiting")
        }

        private func waitingSteer(_ text: String, ticket: UInt64, on fixture: Fixture) async throws -> WaitOutcome {
            let viewModel = fixture.viewModel
            let caller = WaitOutcome()
            fixture.cleanup.join(Task { @MainActor in
                do {
                    _ = try await viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: text, allowStartingRun: false)
                } catch {
                    caller.error = error
                }
                caller.finished = true
            })
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: ticket) }
            return caller
        }

        func testCodexStopReportsAWaitingAutomatedSteerBeforeReadinessReturns() async throws {
            for rebound in [false, true] {
                let fixture = try await holdSteerAtReadiness()
                let session = fixture.session
                let viewModel = fixture.viewModel
                let target = try XCTUnwrap(viewModel.makeComposerProps().cancelTarget)
                let first = try await waitingSteer("automated", ticket: 2, on: fixture)
                let second = try await waitingSteer("follow-up", ticket: 3, on: fixture)
                let workspace = await saveChat(fixture)
                let requests = session.items.filter { $0.kind == .user }.suffix(2)
                XCTAssertEqual(requests.map(\.text), ["automated", "follow-up"])

                await viewModel.cancelAgentRun(target: target)
                try await eventually { first.finished && second.finished }
                for caller in [first, second] {
                    if let error = caller.error, case let MCPError.invalidParams(message) = error {
                        XCTAssertTrue(message?.contains("cancelled") == true)
                    } else {
                        XCTFail("Expected a cancelled steer, got \(String(describing: caller.error))")
                    }
                }
                if rebound {
                    await viewModel.flushSave(for: fixture.tabID)
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                    session.replaceItems([])
                }
                fixture.readiness.release(2, ready: true)
                try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
                if !rebound {
                    await viewModel.flushSave(for: fixture.tabID)
                }
                let reopened = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
                let rows = try XCTUnwrap(reopened).workingSourceItems()
                if rebound {
                    XCTAssertEqual(rows.filter { $0.kind == .user }.suffix(2).map(\.text), ["automated", "follow-up"])
                    XCTAssertTrue(fixture.errorTexts.isEmpty)
                } else {
                    XCTAssertEqual(session.draftText, "held")
                    XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.text), ["first"])
                    for request in requests {
                        let errors = rows.filter { $0.kind == .error && $0.text.contains("wasn't sent") && $0.text.contains(request.text) }
                        XCTAssertEqual(errors.map(\.sequenceIndex), [request.sequenceIndex])
                    }
                }
            }
        }

        func testCodexStopWithdrawsOnlyTheRefusedRequestsFromTheReopenedChat() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            let result = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "automated", allowStartingRun: false)
            XCTAssertEqual(result, .queuedFollowUp)
            let upload = try stagedImage()
            session.pendingImageAttachments = [upload.attachment]
            try await queueTypedFollowUp("first", on: fixture)
            fixture.viewModel.storeDraftText(for: fixture.tabID, "new typing")
            let workspace = await saveChat(fixture)
            let requests = session.transcript.turns.compactMap(\.request)
            XCTAssertEqual(requests.map(\.text), ["first", "queued follow-up", "automated", "first"])
            let original = try XCTUnwrap(requests.first).id

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            await fixture.viewModel.flushSave(for: fixture.tabID)
            let reopened = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
            let rows = try XCTUnwrap(reopened).workingSourceItems()
            XCTAssertEqual(session.draftText, "queued follow-up\nfirst\nnew typing")
            XCTAssertEqual(session.pendingImageAttachments, [upload.attachment])
            XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path))
            XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), [original])
            XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.id }, [original])
            XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.id), [original])
            XCTAssertEqual(rows.filter { $0.kind == .error && $0.text.contains("automated") }.count, 1)
        }

        func testCodexStopReturnsTheDraftOnceButKeepsARequestWithAReply() async throws {
            let fixture = makeFixture()
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            try await queueTypedFollowUp("disputed", on: fixture)
            let session = fixture.session
            session.appendItem(.assistant("reply", sequenceIndex: session.nextSequenceIndex))
            _ = await saveChat(fixture)
            let disputed = try XCTUnwrap(session.transcript.turns.last?.request?.id)

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            XCTAssertEqual(session.draftText, "queued follow-up\ndisputed")
            XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["first", "disputed"])
            XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, ["first", "disputed"])
            XCTAssertFalse(session.pendingTurnRuntimeAnchors.contains { $0.userItemID == disputed })
        }

        func testCodexStopWithdrawsTheQueuedDraftBeforeReportingAnUnclaimedSteer() async throws {
            for authorized in [false, true] {
                let fixture = makeFixture()
                try await queueFollowUp(behindTurn: "turn-1", on: fixture)
                let session = fixture.session
                let tracker = session.codexSteerAckTracker
                let attempt = tracker.beginAttempt()
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID, codexAttemptID: attempt), .submitted)
                let workspace = await saveChat(fixture)
                if authorized {
                    tracker.authorizeDispatch(attemptID: attempt)
                }
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                await fixture.viewModel.flushSave(for: fixture.tabID)
                let reopened = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
                let rows = try XCTUnwrap(reopened).workingSourceItems()
                XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.text), ["first"], "authorized: \(authorized)")
                XCTAssertEqual(rows.filter { $0.kind == .error && $0.text.contains("wasn't sent") && $0.text.contains("steer") }.count, 1, "authorized: \(authorized)")
            }
        }

        func testCodexRetentionNoticeDoesNotKeepAnUnauthorizedFollower() async throws {
            for hasReply in [true, false] {
                let fixture = makeFixture()
                try await queueFollowUp(behindTurn: "turn-1", on: fixture)
                let session = fixture.session
                if hasReply {
                    showTab(of: fixture)
                    session.appendItem(.assistant("reply", sequenceIndex: session.nextSequenceIndex))
                }
                let tracker = session.codexSteerAckTracker
                let attempt = tracker.beginAttempt()
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "follower", tabID: fixture.tabID, codexAttemptID: attempt), .submitted)
                _ = await saveChat(fixture)
                XCTAssertEqual(session.transcript.turns.last?.request?.text, "follower")
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                tracker.cancel(attemptID: attempt)
                try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
                XCTAssertEqual(session.draftText, "queued follow-up")
                XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, hasReply ? ["first", "queued follow-up"] : ["first"])
                if hasReply {
                    XCTAssertTrue(zip(session.items, session.items.dropFirst()).contains { request, notice in
                        request.kind == .user && request.text == "queued follow-up"
                            && notice.kind == .error && notice.text.contains("Unsent input was kept in the chat")
                    })
                }
            }
        }

        func testCodexStopBeforeDispatchReturnsTheClaimedHeadFirst() async throws {
            let fixture = makeFixture()
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            let session = fixture.session
            let tag = AgentTaggedFileAttachment(relativePath: "Sources/Test.swift", displayName: "Test.swift")
            for text in ["sibling", "last"] {
                session.pendingTaggedFileAttachments = [tag]
                try await queueTypedFollowUp(text, on: fixture)
            }
            _ = await saveChat(fixture)
            var head = session.codexFallbackQueue.removeFirst()
            head.state = .dispatching
            session.codexFallbackDispatchInFlight = head

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            XCTAssertEqual(session.draftText, "queued follow-up\nsibling\nlast")
            XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
            XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["first"])
            XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, ["first"])
        }

        private enum ChatDrop: CaseIterable {
            case archive, workspaceSwitch, windowClose
        }

        /// Drops the fixture's chat, lets the send that was on its way go on, and returns what the chat's
        /// file holds after the last write. An archive stops the run after it dropped the chat, so there
        /// the send ends before the run does.
        private func drop(
            _ fixture: Fixture,
            by drop: ChatDrop,
            savedIn workspace: WorkspaceModel,
            releasing hold: StartupTestHeldGate
        ) async throws -> AgentSession {
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let gate = fixture.session.codexDispatchSerialGate
            let start = fixture.session.unresolvedStartupTicket?.task
            @MainActor func letTheSendEnd() async {
                hold.release()
                fixture.readiness.releaseAll(ready: true)
                await startupTestJoinBounded(start ?? Task {})
                let ended = await startupTestWaitBounded { !gate.hasOutstandingTicket }
                XCTAssertTrue(ended, "\(drop): the send didn't end")
            }
            viewModel.test_setComposeTabRemovalTeardownObserver { _ in await letTheSendEnd() }
            try await settleWithin(on: fixture) {
                switch drop {
                case .archive:
                    _ = await viewModel.handleComposeTabsDidRemove([tabID], reason: .stash, workspaceID: UUID())
                case .workspaceSwitch:
                    await viewModel.handleWorkspaceSwitch(WorkspaceModel(name: "Other", repoPaths: []))
                case .windowClose:
                    break
                }
                // Closing the window also waits for the writes of chats dropped before.
                await viewModel.prepareForWindowClose()
            }
            await letTheSendEnd()
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
            return try XCTUnwrap(saved)
        }

        private enum CodexWait: CaseIterable {
            case inTheQueue, behindAMessageBeingPrepared, behindAMessageTheRunnerHolds, forCodexToStart
        }

        /// A chat where "held" was sent with `files` and Codex doesn't have it yet. Codex has "first",
        /// unless "held" is the message that starts it.
        private func fixtureHoldingAMessage(
            _ wait: CodexWait,
            hold: StartupTestHeldGate,
            files: (image: AgentImageAttachment, tag: AgentTaggedFileAttachment)
        ) async throws -> Fixture {
            let fixture: Fixture
            switch wait {
            case .inTheQueue:
                fixture = try await steeringFixture()
                fixture.controller.steerError = turnIsNotSteerable
            case .behindAMessageBeingPrepared:
                fixture = try await steeringFixture(preparing: hold)
            case .behindAMessageTheRunnerHolds:
                fixture = try await steeringFixture(gatedReadinessCalls: [2])
            case .forCodexToStart:
                fixture = makeFixture(gatedReadinessCalls: [1])
                fixture.session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
            }
            let session = fixture.session
            session.pendingImageAttachments = [files.image]
            session.pendingTaggedFileAttachments = [files.tag]
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted)
            try await eventually {
                switch wait {
                case .inTheQueue: session.codexFallbackQueue.count == 1
                case .behindAMessageBeingPrepared: hold.isWaiting
                case .behindAMessageTheRunnerHolds: fixture.readiness.isWaiting(2)
                case .forCodexToStart: fixture.readiness.isWaiting(1)
                }
            }
            return fixture
        }

        /// A chat is dropped while messages wait for Codex: in the queue for its next turn, behind one that
        /// is being handed over, or for Codex to start. Codex has none of them, so the chat's file has each
        /// once in its message box, above newer typing, and none as sent. The send that was in progress
        /// writes nothing afterwards.
        func testDroppingAChatReturnsTheMessagesCodexDoesNotHave() async throws {
            for (drop, wait) in ChatDrop.allCases.flatMap({ drop in CodexWait.allCases.map { (drop, $0) } }) {
                let label = "\(drop), \(wait)"
                let hold = StartupTestHeldGate()
                let upload = try stagedImage()
                let file = AgentTaggedFileAttachment(relativePath: "kept.swift", displayName: "kept.swift")
                let fixture = try await fixtureHoldingAMessage(wait, hold: hold, files: (upload.attachment, file))
                let session = fixture.session
                let viewModel = fixture.viewModel
                // The app refuses a second typed message until Codex has started.
                let codexStarts = wait == .forCodexToStart
                if !codexStarts {
                    XCTAssertEqual(viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted, label)
                    try await eventually {
                        session.codexFallbackQueue.count == 2 || session.codexDispatchSerialGate.test_hasWaiter(for: 2)
                    }
                }
                viewModel.storeDraftText(for: fixture.tabID, "typed since")
                let workspace = await saveChat(fixture)
                let sent = codexStarts ? [] : ["first"]
                let returned = codexStarts ? ["held"] : ["held", "waiting"]
                XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, sent + returned, label)
                let steers = fixture.controller.steerUserTurnTexts

                let saved = try await self.drop(fixture, by: drop, savedIn: workspace, releasing: hold)

                let unsentText = (returned + ["typed since"]).joined(separator: "\n")
                XCTAssertEqual(saved.workingSourceItems().filter { $0.kind == .user }.map(\.text), sent, label)
                XCTAssertGreaterThan(try XCTUnwrap(saved.itemCount), 0, "\(label): the archive lists only chats with rows")
                XCTAssertEqual(saved.unsentMessage?.text, unsentText, label)
                XCTAssertEqual(saved.unsentMessage?.images, [upload.attachment], label)
                XCTAssertEqual(saved.unsentMessage?.taggedFiles, [file], label)
                XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path), label)
                XCTAssertEqual(session.draftText, unsentText, "\(label): returned once")
                // A late return would go to the tab's draft, which is empty once the file has the text.
                XCTAssertEqual(
                    viewModel.retrieveDraftText(for: fixture.tabID),
                    drop == .windowClose ? unsentText : "",
                    "\(label): returned after the drop"
                )
                XCTAssertEqual(fixture.controller.startUserTurnTexts, sent, label)
                XCTAssertEqual(fixture.controller.steerUserTurnTexts, steers, label)
            }
        }

        /// The start of a new chat's first message fails while the chat is dropped, before or after the
        /// app took the chat. Codex never got the message, so it's in the message box either way.
        func testDroppingAChatWhoseStartFailsReturnsItsMessage() async throws {
            for (drop, failsFirst) in ChatDrop.allCases.flatMap({ [($0, false), ($0, true)] }) {
                let label = "\(drop), the start failed first: \(failsFirst)"
                let fixture = makeFixture(gatedReadinessCalls: [1])
                fixture.session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted, label)
                try await eventually { fixture.readiness.isWaiting(1) }
                fixture.viewModel.storeDraftText(for: fixture.tabID, "typed since")
                let workspace = await saveChat(fixture)

                fixture.readiness.release(1, failingWith: MCPBootstrapReadinessError.routingUnavailable)
                if failsFirst {
                    try await eventually { !fixture.errorTexts.isEmpty }
                }
                let saved = try await self.drop(fixture, by: drop, savedIn: workspace, releasing: StartupTestHeldGate())

                XCTAssertEqual(saved.workingSourceItems().filter { $0.kind == .user }.map(\.text), [], label)
                XCTAssertGreaterThan(try XCTUnwrap(saved.itemCount), 0, "\(label): the archive lists only chats with rows")
                XCTAssertEqual(saved.unsentMessage?.text, "held\ntyped since", label)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], label)
            }
        }

        /// The message of an `agent_run` start isn't the user's, so the chat reports it and the message box
        /// keeps only what was typed.
        func testDroppingAChatReportsTheAgentRunMessageThatStartsCodex() async throws {
            for drop in ChatDrop.allCases {
                let fixture = makeFixture(gatedReadinessCalls: [1])
                fixture.session.testInstallPersistentSessionBinding(sessionID: fixture.sessionID)
                XCTAssertEqual(fixture.submitAsMCPDispatch("held"), .submitted, "\(drop)")
                try await eventually { fixture.readiness.isWaiting(1) }
                fixture.viewModel.storeDraftText(for: fixture.tabID, "typed since")
                let workspace = await saveChat(fixture)

                let saved = try await self.drop(fixture, by: drop, savedIn: workspace, releasing: StartupTestHeldGate())

                XCTAssertEqual(saved.workingSourceItems().map(\.text), ["This message wasn't sent:\nheld"], "\(drop)")
                XCTAssertEqual(saved.unsentMessage?.text, "typed since", "\(drop)")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], "\(drop)")
            }
        }

        /// Codex may have a message whose write has begun, so it stays sent, whoever sent it. The one behind
        /// it goes back.
        func testDroppingAChatDuringAWriteLeavesThatMessageSent() async throws {
            for (drop, isAutomated) in ChatDrop.allCases.flatMap({ [($0, false), ($0, true)] }) {
                let label = "\(drop), \(isAutomated ? "sent by an agent" : "typed")"
                let fixture = try await steeringFixture()
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                fixture.controller.steer = { target, _ in
                    await hold.wait()
                    return target
                }
                let tracker = fixture.session.codexSteerAckTracker
                let attempt = isAutomated ? tracker.beginAttempt() : nil
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "writing", tabID: fixture.tabID, codexAttemptID: attempt),
                    .submitted,
                    label
                )
                if let attempt {
                    tracker.authorizeDispatch(attemptID: attempt)
                }
                try await eventually { hold.isWaiting }
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "waiting", tabID: fixture.tabID), .submitted, label)
                let workspace = await saveChat(fixture)

                let saved = try await self.drop(fixture, by: drop, savedIn: workspace, releasing: hold)

                let rows = saved.workingSourceItems()
                XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.text), ["first", "writing"], label)
                XCTAssertFalse(rows.contains { $0.text.contains("wasn't sent") }, label)
                XCTAssertEqual(saved.unsentMessage?.text, "waiting", label)
            }
        }

        /// The chat says which `agent_run` messages weren't sent, as it does after Stop, also when a Stop
        /// came just before. They stay out of the message box.
        func testArchivingReportsTheAutomatedSteersCodexDoesNotHave() async throws {
            for stopsFirst in [false, true] {
                let label = "Stop came first: \(stopsFirst)"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                let session = fixture.session
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                try await queueFollowUp(behindTurn: "turn-1", on: fixture)
                let result = try await viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "queued steer", allowStartingRun: false)
                XCTAssertEqual(result, .queuedFollowUp, label)
                viewModel.test_beforeStartMessageAugmentation = { text in
                    if text == "held" {
                        await hold.wait()
                    }
                }
                XCTAssertEqual(viewModel.submitUserTurn(text: "held", tabID: fixture.tabID), .submitted, label)
                try await eventually { hold.isWaiting }
                let caller = try await waitingSteer("waiting steer", ticket: 4, on: fixture)
                let workspace = await saveChat(fixture)
                XCTAssertEqual(
                    session.transcript.turns.compactMap { $0.request?.text },
                    ["first", "queued follow-up", "queued steer", "held", "waiting steer"],
                    label
                )
                if stopsFirst {
                    await viewModel.cancelAgentRun(tabID: fixture.tabID)
                }

                let saved = try await drop(fixture, by: .archive, savedIn: workspace, releasing: hold)

                let rows = saved.workingSourceItems()
                XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.text), ["first"], label)
                for text in ["queued steer", "waiting steer"] {
                    let errors = rows.filter { $0.kind == .error && $0.text.contains("wasn't sent:\n\(text)") }
                    XCTAssertEqual(errors.count, 1, "\(label), \(text)")
                }
                XCTAssertEqual(saved.unsentMessage?.text, "queued follow-up\nheld", label)
                try await eventually { caller.finished }
                XCTAssertNotNil(caller.error, label)
            }
        }

        func testCodexControlResetDoesNotReturnAnOldQueueToAReboundChat() async throws {
            let fixture = makeFixture()
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            let session = fixture.session
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            session.draftText = "replacement"
            let rows = session.items.map(\.id)

            fixture.viewModel.test_codexCoordinator.handleMCPControlReset(for: session, reason: "reset")
            XCTAssertEqual(session.draftText, "replacement")
            XCTAssertEqual(session.items.map(\.id), rows)
        }

        func testCodexRejectedPublicationDoesNotWithdrawTheNewQueueHead() async throws {
            let fixture = makeFixture()
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            try await queueTypedFollowUp("replacement", on: fixture)
            fixture.viewModel.test_setTerminalPublicationOverride { revision, _, session in
                session.codexFallbackQueue.removeAll { $0.id == revision.providerSuccessorID }
                return .rejected(reason: "activation_replaced")
            }
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-1", status: .completed), session: fixture.session, sourceController: fixture.controller
            )
            XCTAssertEqual(fixture.session.codexFallbackQueue.map(\.draftText), ["replacement"])
            XCTAssertEqual(fixture.session.draftText, "")
        }

        private func startQueuedTurnHoldingReceipt(on fixture: Fixture) async throws -> StartupTestHeldGate {
            let session = fixture.session
            let request = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(request)
            fixture.controller.startUserTurnHold = request
            let coordinator = fixture.viewModel.test_codexCoordinator
            await coordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-1", status: .completed), session: session, sourceController: fixture.controller
            )
            try await eventually { request.isWaiting }
            await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-2"), session: session, sourceController: fixture.controller)
            return request
        }

        func testCodexCompletionBeforeTheQueuedWriteReturnsReleasesTheClaim() async throws {
            for (hasSibling, failsDuringPublication) in [(false, false), (true, false), (true, true)] {
                let fixture = makeFixture()
                try await queueFollowUp(behindTurn: "turn-1", on: fixture)
                if hasSibling {
                    try await queueTypedFollowUp("sibling", on: fixture)
                }
                let session = fixture.session
                fixture.controller.startUserTurnError = CancellationError()
                let request = try await startQueuedTurnHoldingReceipt(on: fixture)
                let workspace = await saveChat(fixture)
                fixture.viewModel.test_setTerminalPublicationOverride { [controller = fixture.controller] _, _, _ in
                    if failsDuringPublication {
                        request.release()
                        let failed = await startupTestWaitBounded { controller.failedStartUserTurnCount == 1 }
                        XCTAssertTrue(failed)
                    }
                    return .rejected(reason: "activation_replaced")
                }
                await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                    .turnCompleted(turnID: "turn-2", status: .completed), session: session, sourceController: fixture.controller
                )
                request.release()
                try await eventually { fixture.controller.failedStartUserTurnCount == 1 }
                XCTAssertNil(session.codexFallbackDispatchInFlight)
                XCTAssertEqual(session.draftText, hasSibling ? "sibling" : "")
                XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, ["first", "queued follow-up"])
                await fixture.viewModel.flushSave(for: fixture.tabID)
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
                let turn = try XCTUnwrap(saved?.transcript?.turns.last)
                XCTAssertEqual(turn.request?.text, "queued follow-up")
                XCTAssertEqual(turn.allActivities.filter { $0.text.contains("Codex may have received this message") }.count, 1)
            }
        }

        func testCodexLateReceiptDoesNotLeaveAWarningOnTheReturnedSibling() async throws {
            let fixture = makeFixture()
            try await queueFollowUp(behindTurn: "turn-1", on: fixture)
            try await queueTypedFollowUp("sibling", on: fixture)
            let session = fixture.session
            let request = try await startQueuedTurnHoldingReceipt(on: fixture)
            let delivery = try XCTUnwrap(session.codexFallbackDispatchInFlight?.delivery)
            fixture.viewModel.test_setTerminalPublicationOverride { _, _, _ in .rejected(reason: "activation_replaced") }
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-2", status: .completed), session: session, sourceController: fixture.controller
            )
            request.release()
            try await eventually { delivery.state == .accepted }
            XCTAssertEqual(session.draftText, "sibling")
            XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, ["first", "queued follow-up"])
            XCTAssertFalse(fixture.errorTexts.contains { $0.contains("Codex may have received this message") })
        }

        func testCodexAcceptedQueuedImageStaysInTheChatAfterCompletionOrStop() async throws {
            for stop in [false, true] {
                let fixture = makeFixture()
                let upload = try stagedImage()
                try await queueFollowUp(behindTurn: "turn-1", on: fixture, image: upload.attachment)
                let session = fixture.session
                let delivery = try XCTUnwrap(session.codexFallbackQueue.first?.delivery)
                let request = try await startQueuedTurnHoldingReceipt(on: fixture)
                request.release()
                try await eventually { delivery.state == .accepted }
                if stop {
                    await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                } else {
                    await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        .turnCompleted(turnID: "turn-2", status: .completed), session: session, sourceController: fixture.controller
                    )
                    try await fixture.awaitCompletedTurn()
                }
                XCTAssertEqual(session.items.last { $0.kind == .user }?.attachments, [upload.attachment])
                XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path))
                XCTAssertEqual(session.pendingImageAttachments, [])
                XCTAssertEqual(session.draftText, "")
            }
        }

        func testCodexFailedQueuedWriteKeepsTheUploadAndReturnsOnlyTheSibling() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let upload = try stagedImage()
            try await fixture.activateMCPControl(startPending: false)
            let first = try fixture.submit("first")
            try await startupTestJoin(first.task)
            session.pendingImageAttachments = [upload.attachment]
            try await queueTypedFollowUp("writing", on: fixture)
            try await queueTypedFollowUp("sibling", on: fixture)
            session.appendItem(.assistant("reply", sequenceIndex: session.nextSequenceIndex))
            let workspace = await saveChat(fixture)
            fixture.controller.startUserTurnError = NSError(
                domain: "QueuedTurn", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model unavailable"]
            )
            for event: CodexNativeSessionController.Event in [
                .turnStarted(turnID: "turn-1"), .turnCompleted(turnID: "turn-1", status: .completed)
            ] {
                await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(event, session: session, sourceController: fixture.controller)
            }
            try await eventually { fixture.controller.failedStartUserTurnCount == 1 && !session.terminalCommitInProgress }
            XCTAssertEqual(session.draftText, "sibling")
            XCTAssertEqual(session.pendingImageAttachments, [])
            XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path))
            await fixture.viewModel.flushSave(for: fixture.tabID)
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: workspace)
            let turns = try XCTUnwrap(saved?.transcript?.turns)
            XCTAssertEqual(turns.compactMap { $0.request?.text }, ["first", "writing", "sibling"])
            let uncertain = turns.filter { $0.allActivities.contains { $0.text.contains("Codex may have received") } }
            XCTAssertEqual(uncertain.compactMap { $0.request?.text }, ["writing"])
            XCTAssertTrue(uncertain.first?.allActivities.contains { $0.text.contains("Model unavailable") } == true)
        }

        func testCodexUncertainSteerDoesNotKeepTheNextRefusedRequest() async throws {
            let fixture = try await steeringFixture()
            let hold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(hold)
            fixture.controller.steer = { [unowned controller = fixture.controller] _, _ in
                await hold.wait()
                controller.steer = nil
                controller.steerError = .activeTurnNotSteerable(
                    turnKind: "review", failure: .init(method: "turn/steer", code: nil, message: "review", data: nil)
                )
                throw CancellationError()
            }
            let session = fixture.session
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "uncertain", tabID: fixture.tabID), .submitted)
            try await eventually { hold.isWaiting }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "refused", tabID: fixture.tabID), .submitted)
            _ = await saveChat(fixture)
            hold.release()
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            XCTAssertEqual(session.draftText, "refused")
            XCTAssertEqual(session.transcript.turns.compactMap { $0.request?.text }, ["first", "uncertain"])
            XCTAssertTrue(zip(session.items, session.items.dropFirst()).contains { request, notice in
                request.kind == .user && request.text == "uncertain"
                    && notice.kind == .error && notice.text.contains("Codex may have received this message")
            })
        }

        private func holdRefusedSteer(on fixture: Fixture) -> StartupTestHeldGate {
            let hold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(hold)
            fixture.controller.steer = { [mismatch] _, _ in
                await hold.wait()
                throw mismatch
            }
            return hold
        }

        func testCodexRefusedAutomatedSteerLeavesNoRequestAfterStop() async throws {
            let fixture = try await steeringFixture()
            let hold = holdRefusedSteer(on: fixture)
            let send = Task { @MainActor in
                try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "automated", allowStartingRun: false)
            }
            try await eventually { hold.isWaiting }
            _ = await saveChat(fixture)
            XCTAssertEqual(fixture.session.transcript.turns.last?.request?.text, "automated")
            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            hold.release()
            if case .success = await send.result {
                XCTFail("Codex refused the steer")
            }
            try await eventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
            XCTAssertEqual(fixture.session.draftText, "")
            XCTAssertEqual(fixture.session.transcript.turns.compactMap { $0.request?.text }, ["first"])
        }

        func testCodexLostRunBeforeRetryReturnsOnlyTheRefusedInput() async throws {
            for stop in [false, true] {
                let fixture = try await steeringFixture()
                let hold = holdRefusedSteer(on: fixture)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "refused", tabID: fixture.tabID), .submitted)
                try await eventually { hold.isWaiting }
                _ = await saveChat(fixture)
                XCTAssertEqual(fixture.session.transcript.turns.last?.request?.text, "refused")
                if stop {
                    await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                } else {
                    fixture.session.codexController = nil
                }
                hold.release()
                try await eventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
                XCTAssertEqual(fixture.controller.steerUserTurnTexts.count, 1)
                XCTAssertEqual(fixture.session.draftText, "refused")
                XCTAssertEqual(fixture.session.transcript.turns.compactMap { $0.request?.text }, ["first"])
            }
        }

        func testCodexCancelledRetryReportsUncertaintyToTheCaller() async throws {
            let fixture = try await steeringFixture()
            fixture.controller.steer = { [mismatch] target, _ in
                if target == "turn-1" {
                    throw mismatch
                }
                throw CancellationError()
            }
            do {
                _ = try await fixture.viewModel.mcpDispatchInstruction(sessionID: fixture.sessionID, text: "retry", allowStartingRun: false)
                XCTFail("A possible write must not be queued")
            } catch {
                XCTAssertTrue(String(describing: error).contains("Codex may have received this message"), "\(error)")
            }
            XCTAssertTrue(fixture.session.codexFallbackQueue.isEmpty)
            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user && $0.text == "retry" }.count, 1)
        }

        func testCodexStopDuringAWriteKeepsTheRequestAndImageOutOfTheDraft() async throws {
            for start in [true, false] {
                let fixture = start ? makeFixture() : try await steeringFixture()
                let upload = try stagedImage()
                fixture.session.pendingImageAttachments = [upload.attachment]
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                fixture.controller.startUserTurnHold = hold
                fixture.controller.startUserTurnError = CancellationError()
                fixture.controller.steer = { _, _ in
                    await hold.wait()
                    throw CancellationError()
                }
                let ticket = start ? try fixture.submit("writing") : nil
                if !start {
                    XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "writing", tabID: fixture.tabID), .submitted)
                }
                try await eventually { hold.isWaiting }
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                hold.release()
                if let ticket {
                    try await startupTestJoin(ticket.task)
                }
                try await eventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
                XCTAssertEqual(fixture.session.items.filter { $0.kind == .user && $0.text == "writing" }.count, 1)
                XCTAssertEqual(fixture.session.draftText, "")
                XCTAssertEqual(fixture.session.pendingImageAttachments, [])
                XCTAssertTrue(FileManager.default.fileExists(atPath: upload.fileURL.path))
                XCTAssertTrue(fixture.errorTexts.contains { $0.contains("Codex may have received this message") })
            }
        }

        /// A cancel that arrives while a follow-up is queued behind a finished turn stops the follow-up's run, also when
        /// that run begins while the cancel waits. A stop of the run would also take a message that was queued behind it
        /// since, so the cancel then stops nothing and says so.
        func testAgentCancelStopsTheRunOfTheQueuedFollowUpThatItFound() async throws {
            try await cancelTheRunOfAQueuedFollowUp(withALaterMessage: false)
            try await cancelTheRunOfAQueuedFollowUp(withALaterMessage: true)
        }

        private func cancelTheRunOfAQueuedFollowUp(withALaterMessage hasLaterMessage: Bool) async throws {
            let fixture = makeFixture()
            let session = fixture.session
            var service = try await makeAgentRunService(on: fixture)
            let publication = try await holdPublicationWithQueuedFollowUp(on: fixture)
            let request = StartupTestHeldGate()
            let state = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(contentsOf: [request, state])
            XCTAssertTrue(session.mcpFollowUpRunPending)

            service.currentSnapshotProvider = { _, _ in
                await state.wait()
                return nil
            }
            let cancel = StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service)
            try await eventually { state.isWaiting }
            fixture.controller.startUserTurnHold = request
            publication.release()
            try await eventually { request.isWaiting }
            XCTAssertEqual(session.runState, .running)
            if hasLaterMessage {
                try await queueTypedFollowUp("later", on: fixture)
            }
            state.release()

            let returned = await cancel.value()
            let reply = try XCTUnwrap(returned)
            guard !hasLaterMessage else {
                XCTAssertEqual(reply["status_text"]?.stringValue, AgentRunMCPToolService.cancelLeftSharedRun)
                XCTAssertEqual(session.runState, .running)
                XCTAssertEqual(session.codexFallbackQueue.map(\.draftText), ["later"])
                return
            }
            XCTAssertEqual(session.runState, .cancelled, "\(reply)")
            XCTAssertNotEqual(reply["status_text"]?.stringValue, AgentRunMCPToolService.cancelLeftLaterWork)
        }

        /// An agent cancels its follow-up to a finished turn before the follow-up begins. The chat still shows the
        /// finished turn's result then, and keeps it. Codex never gets the message, and the next one goes through.
        func testAgentCancelStopsAFollowUpThatWaitsToBeginAfterAFinishedTurn() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let service = try await makeAgentRunService(on: fixture)
            try await fixture.activateMCPControl(startPending: false)
            try await completeAnsweredTurn(on: fixture)
            let epoch = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(epoch)
            session.mcpEpochPreparation = Task { await epoch.wait() }

            let steer = StartupTestAgentRunCall("steer", sessionID: fixture.sessionID, message: "second", through: service)
            try await eventually { session.test_mcpEpochPreparationWaiterCount == 2 }
            let ticket = try XCTUnwrap(session.unresolvedStartupTicket)
            fixture.cleanup.tickets.append(ticket)
            let reply = await StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service).value()
            XCTAssertEqual(reply?["status"]?.stringValue, "cancelled")
            XCTAssertNil(reply?["assistant_text"], "The reply shows the answer of the finished turn")
            epoch.release()
            try await startupTestJoin(ticket.task)
            let steered = await steer.value()
            XCTAssertEqual(steered?["status"]?.stringValue, "cancelled", "The sender reads the finished turn as its answer")
            XCTAssertNil(steered?["assistant_text"])

            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            XCTAssertFalse(session.mcpFollowUpRunPending)
            for op in ["poll", "wait"] {
                let seen = await StartupTestAgentRunCall(op, sessionID: fixture.sessionID, through: service).value()
                XCTAssertEqual(seen?["status"]?.stringValue, "completed", op)
            }
            _ = await StartupTestAgentRunCall("steer", sessionID: fixture.sessionID, message: "third", through: service).value()
            try await eventually { fixture.controller.startUserTurnTexts == ["first", "third"] }
        }

        /// A caller that waits for the first message of a chat learns that the message was cancelled before it began.
        func testWaitEndsWhenTheFirstMessageIsCancelledBeforeItBegins() async throws {
            let fixture = makeFixture()
            var service = try await makeAgentRunService(on: fixture)
            let waitBegan = StartupTestCompletionFlag()
            service.beginAgentRunWait = { _, _, _ in
                await MainActor.run { waitBegan.value = true }
                return nil
            }
            try await fixture.activateMCPControl()
            let epoch = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(epoch)
            fixture.session.mcpEpochPreparation = Task { await epoch.wait() }
            _ = try fixture.submit("first")
            try await eventually { fixture.session.test_mcpEpochPreparationWaiterCount == 1 }
            let wait = StartupTestAgentRunCall("wait", sessionID: fixture.sessionID, through: service)
            try await eventually { waitBegan.value }

            let reply = await StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service).value()
            XCTAssertEqual(reply?["status"]?.stringValue, "cancelled")
            let result = await wait.value()
            XCTAssertEqual(result?["status"]?.stringValue, "cancelled")
            epoch.release()
            XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
        }

        private enum CancelTestError: Error {
            case codexFailed
        }

        /// Runs a turn to its end, so the session store has its result.
        private func completeAnsweredTurn(on fixture: Fixture) async throws {
            try await startupTestJoin(fixture.submit("first").task)
            fixture.session.appendItem(.assistant("first answer", sequenceIndex: fixture.session.nextSequenceIndex))
            try await fixture.completeActiveTurn(turnID: "turn-1")
            try await fixture.awaitCompletedTurn()
            let registration = try XCTUnwrap(fixture.viewModel.mcpRegistration(sessionID: fixture.sessionID))
            let finished = try await storeSnapshot(for: registration) { $0?.status.isTerminal == true }
            XCTAssertEqual(finished?.status, .completed)
        }

        /// A cancel stops a `/compact` that waits for Codex, one that Codex runs, and one that Codex gets while the cancel
        /// waits. The earlier turn's answer isn't part of the reply but stays readable, and the chat takes a message
        /// afterwards. If Codex then fails to start for a cancelled command, the chat doesn't show that.
        func testAgentCancelStopsACompaction() async throws {
            enum Stage: CaseIterable {
                case waiting, waitingForACodexThatFails, sentDuringTheCancel, running
            }
            for stage in Stage.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                let caller = StartupTestHeldGate()
                let codexStart = StartupTestHeldGate()
                let request = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(contentsOf: [caller, codexStart, request])
                if stage == .running {
                    codexStart.release()
                }
                try await fixture.activateMCPControl(startPending: false)
                try await completeAnsweredTurn(on: fixture)
                var codexFails = stage == .waitingForACodexThatFails
                fixture.controller.startupHook = { _ in
                    await codexStart.wait()
                    if codexFails {
                        codexFails = false
                        throw CancelTestError.codexFailed
                    }
                }
                fixture.controller.compactHold = request
                session.codexNeedsReconnect = true
                let service = try await makeAgentRunService(on: fixture, callerHeldAt: stage == .sentDuringTheCancel ? caller : nil)
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand
                )
                try await eventually { stage == .running ? request.isWaiting : codexStart.isWaiting }

                let cancel = StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service)
                if stage == .sentDuringTheCancel {
                    try await eventually { caller.isWaiting }
                    codexStart.release()
                    try await eventually { request.isWaiting }
                    caller.release()
                }
                let reply = await cancel.value()
                let isWithdrawn = stage == .waiting || stage == .waitingForACodexThatFails
                if isWithdrawn {
                    XCTAssertEqual(reply?["status_text"]?.stringValue, AgentRunMCPToolService.cancelWithdrewCompaction)
                } else {
                    XCTAssertEqual(reply?["status"]?.stringValue, "cancelled", "\(stage)")
                }
                XCTAssertNil(reply?["assistant_text"], "\(stage)")
                XCTAssertFalse(session.isCodexCompactionInFlight, "\(stage)")
                let seen = await StartupTestAgentRunCall("wait", sessionID: fixture.sessionID, through: service).value()
                XCTAssertEqual(seen?["status"]?.stringValue, "completed", "\(stage)")
                XCTAssertEqual(seen?["assistant_text"]?.stringValue, "first answer", "\(stage)")
                codexStart.release()
                request.release()
                try await eventually { !codexFails }

                _ = try fixture.submit("after the cancel")
                try await eventually { fixture.controller.startUserTurnTexts == ["first", "after the cancel"] }
                XCTAssertEqual(fixture.controller.compactCallCount, isWithdrawn ? 0 : 1, "\(stage)")
                XCTAssertEqual(fixture.errorTexts, [], "\(stage)")
            }
        }

        /// Follow-ups queued behind a finished turn come back when an agent cancels them while the turn's result is
        /// published, also after the pending flag went. The cancel doesn't wait for the publication. It withdraws a start that
        /// waits beside them, too, and leaves one that came later its flag. A typed message is in the message box once, above
        /// newer typing. One from an agent stays in the chat, marked as not sent.
        func testAgentCancelReturnsTheQueuedFollowUpWhileTheTurnPublishes() async throws {
            enum FollowUp: CaseIterable {
                case typed, typedAndNoLongerPending, typedBesideAStart, typedBeforeAnotherStart, sentByAnAgent
            }
            let queuedImage = AgentImageAttachment(source: .url("https://example.invalid/queued.png"))
            let stagedImage = AgentImageAttachment(source: .url("https://example.invalid/staged.png"))
            for followUp in FollowUp.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                let viewModel = fixture.viewModel
                showTab(of: fixture)
                let caller = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(caller)
                let service = try await makeAgentRunService(
                    on: fixture,
                    callerHeldAt: followUp == .typedBeforeAnotherStart ? caller : nil
                )
                let publication = try await holdPublicationWithQueuedFollowUp(
                    on: fixture,
                    image: followUp == .sentByAnAgent ? nil : queuedImage,
                    sentBy: followUp != .sentByAnAgent ? nil : {
                        _ = await StartupTestAgentRunCall(
                            "steer", sessionID: fixture.sessionID, message: "queued follow-up", through: service
                        ).value()
                    }
                )
                let epoch = session.mcpControlContext?.currentEpoch
                viewModel.storeDraftText(for: fixture.tabID, "typed since")
                session.pendingImageAttachments = [stagedImage]
                if followUp != .typed, followUp != .sentByAnAgent {
                    session.mcpFollowUpRunPending = false
                }
                if followUp == .typedBesideAStart {
                    viewModel.mcpBeginOwnedPendingStart(sessionID: fixture.sessionID, owner: UUID())
                }

                let cancel = StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service)
                var note = AgentRunMCPToolService.cancelWithdrewFollowUps
                let nextOwner = UUID()
                if followUp == .typedBeforeAnotherStart {
                    try await eventually { caller.isWaiting }
                    viewModel.mcpBeginOwnedPendingStart(sessionID: fixture.sessionID, owner: nextOwner)
                    caller.release()
                    note += AgentRunMCPToolService.cancelKeptLaterWorkSuffix
                }
                let reply = await cancel.value()
                XCTAssertTrue(publication.isWaiting, "\(followUp)")
                XCTAssertEqual(reply?["status_text"]?.stringValue, note, "\(followUp)")
                XCTAssertNil(reply?["assistant_text"], "\(followUp)")
                XCTAssertTrue(session.codexFallbackQueue.isEmpty, "\(followUp)")
                if followUp == .typedBeforeAnotherStart {
                    XCTAssertEqual(session.mcpPendingStartOwner, nextOwner)
                    viewModel.setMCPFollowUpRunPending(sessionID: fixture.sessionID, false)
                }
                XCTAssertFalse(session.mcpFollowUpRunPending, "\(followUp)")
                if followUp == .sentByAnAgent {
                    XCTAssertEqual(viewModel.retrieveDraftText(for: fixture.tabID), "typed since")
                    XCTAssertTrue(fixture.errorTexts.contains { $0.hasSuffix("This message wasn't sent:\nqueued follow-up") })
                } else {
                    XCTAssertEqual(
                        viewModel.retrieveDraftText(for: fixture.tabID), "queued follow-up\ntyped since", "\(followUp)"
                    )
                    XCTAssertEqual(session.pendingImageAttachments, [queuedImage, stagedImage], "\(followUp)")
                }

                publication.release()
                try await eventually { !session.terminalCommitInProgress }
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"], "\(followUp)")
                XCTAssertFalse(session.runState.isActive, "\(followUp)")
                XCTAssertEqual(session.mcpControlContext?.currentEpoch, epoch, "\(followUp)")
                for op in ["poll", "wait"] {
                    let seen = await StartupTestAgentRunCall(op, sessionID: fixture.sessionID, through: service).value()
                    XCTAssertEqual(seen?["status"]?.stringValue, "completed", "\(followUp), \(op)")
                }
                session.pendingImageAttachments = []
                _ = try fixture.submit("later")
                try await eventually { fixture.controller.startUserTurnTexts == ["first", "later"] }
            }
        }

        /// The store can give a queued follow-up its turn just before the follow-up is withdrawn. That turn then ends as
        /// cancelled, without the finished turn's answer, so a caller that already waits for it gets a result.
        func testWithdrawnFollowUpEndsTheTurnThatTheStoreAlreadyGaveIt() async throws {
            enum Withdrawal: CaseIterable {
                case agentCancel, workspaceSwitch
            }
            for withdrawal in Withdrawal.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                let viewModel = fixture.viewModel
                let service = try await makeAgentRunService(on: fixture)
                try await queueFollowUp(behindTurn: "turn-1", on: fixture)
                session.appendItem(.assistant("first answer", sequenceIndex: session.nextSequenceIndex))
                let cursor = try XCTUnwrap(viewModel.mcpWaitCursor(sessionID: fixture.sessionID))
                let stored = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(stored)
                viewModel.test_afterTerminalPublicationStored = { [weak viewModel] in
                    viewModel?.test_afterTerminalPublicationStored = nil
                    await stored.wait()
                }
                let completion = Task { @MainActor in
                    await viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        .turnCompleted(turnID: "turn-1", status: .completed),
                        session: session,
                        sourceController: fixture.controller
                    )
                }
                fixture.cleanup.join(completion)
                try await eventually { stored.isWaiting }
                let followUpEpoch = await AgentRunSessionStore.currentEpoch(for: cursor.registration)
                XCTAssertNotEqual(followUpEpoch, cursor.epoch, "\(withdrawal)")
                let outcome = StoreWaitOutcome()
                let waiter = Task { @MainActor in
                    outcome.snapshot = await Self.waitForActionableSnapshot(from: cursor)
                    outcome.finished = true
                }
                fixture.cleanup.releases.append { waiter.cancel() }

                switch withdrawal {
                case .agentCancel:
                    let reply = await StartupTestAgentRunCall("cancel", sessionID: fixture.sessionID, through: service).value()
                    XCTAssertEqual(reply?["status_text"]?.stringValue, AgentRunMCPToolService.cancelWithdrewFollowUps)
                case .workspaceSwitch:
                    let provider = AgentModeWorkspaceSwitchSessionProvider(agentModeViewModel: viewModel)
                    let cancelled = Task { await provider.cancelSwitchSessions() }
                    fixture.cleanup.join(cancelled)
                    try await eventually { session.codexFallbackQueue.isEmpty }
                }
                stored.release()
                try await eventually { !session.terminalCommitInProgress }

                _ = await startupTestWaitBounded(until: { outcome.finished })
                XCTAssertEqual(outcome.snapshot?.status, .cancelled, "\(withdrawal): the caller that waits gets no result")
                XCTAssertNil(outcome.snapshot?.latestAssistantPreview, "\(withdrawal)")
                let seen = await StartupTestAgentRunCall("poll", sessionID: fixture.sessionID, through: service).value()
                XCTAssertEqual(seen?["status"]?.stringValue, "cancelled", "\(withdrawal)")
                XCTAssertNil(seen?["assistant_text"], "\(withdrawal)")
                let currentEpoch = await AgentRunSessionStore.currentEpoch(for: cursor.registration)
                XCTAssertEqual(currentEpoch, followUpEpoch, "\(withdrawal)")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"], "\(withdrawal)")
                _ = try fixture.submit("later")
                try await eventually { fixture.controller.startUserTurnTexts == ["first", "later"] }
            }
        }

        /// `agent_run` on the fixture's chat. With `caller`, a call waits there after it arrived and before it reads the
        /// chat's state again.
        private func makeAgentRunService(
            on fixture: Fixture,
            callerHeldAt caller: StartupTestHeldGate? = nil
        ) async throws -> AgentRunMCPToolService {
            let context = try await AgentRunMCPControlledSessionContext.make(
                workspaceNamePrefix: "Agent Run",
                workspaceSwitchReason: "agentRunStartupSnapshotTests",
                clientName: "agent-run-startup-snapshot-tests",
                unusedStartRunMessage: "These tests start no new session"
            )
            addTeardownBlock { await context.cleanup() }
            let window = context.window
            var service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    await caller?.wait()
                    return .init(connectionID: nil, clientName: nil, windowID: window.windowID)
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                callingAgent: { _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("These tests start no new session")
                }
            )
            service.testAgentModeViewModel = fixture.viewModel
            return service
        }

        /// Starts a turn that Codex can't steer and queues a follow-up behind it, typed unless `steer` sends it.
        private func queueFollowUp(
            behindTurn turnID: String,
            on fixture: Fixture,
            image: AgentImageAttachment? = nil,
            sentBy steer: (() async -> Void)? = nil
        ) async throws {
            let session = fixture.session
            try await fixture.activateMCPControl(startPending: false)
            let first = try fixture.submit("first")
            try await startupTestJoin(first.task)
            await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: turnID),
                session: session,
                sourceController: fixture.controller
            )
            fixture.controller.steerError = turnIsNotSteerable
            if let image {
                session.pendingImageAttachments = [image]
            }
            if let steer {
                await steer()
            } else {
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "queued follow-up", tabID: fixture.tabID), .submitted)
            }
            try await eventually { session.codexFallbackQueue.contains { $0.draftText == "queued follow-up" } }
            // The submission clears the pending flag when it returns, a moment after its message joined the queue.
            try await eventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
        }

        /// `/compact` checks again for a message on its way once Codex is ready, because the message
        /// would be queued behind the compaction. The command then reports that it couldn't run and
        /// begins no attempt. A run that begins meanwhile already ends the wait for Codex.
        func testCompactChecksAgainForAMessageOnceCodexIsReady() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            session.codexConversationID = "startup-ticket-test"
            let resume = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(resume)
            fixture.controller.startupHook = { _ in await resume.wait() }
            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                .submittedControlPlaneCommand
            )
            try await eventually { resume.isWaiting }
            let ticket = session.codexDispatchSerialGate.issueTicket()
            fixture.cleanup.releases.append { session.codexDispatchSerialGate.cancel(ticket) }

            resume.release()

            try await eventually { !fixture.errorTexts.isEmpty }
            XCTAssertEqual(fixture.errorTexts, [CodexAgentModeCoordinator.compactDuringTurnMessage])
            XCTAssertEqual(fixture.controller.compactCallCount, 0)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertNil(session.codexPendingTurnKind)
        }

        /// A compaction request that fails after its controller was replaced or dropped ends the
        /// compaction's attempt, so the chat takes messages again. A replacement that already reports
        /// the compaction's turn keeps the compaction, and its refusal, going, also when the turn had
        /// started on the first controller and the replacement can't tell its kind.
        func testFailedRequestAfterItsControllerChangedEndsTheCompactionUnlessTheReplacementRunsIt() async throws {
            enum ControllerChange: CaseIterable {
                case replaced
                case removed
                case replacedByOneRunningTheCompaction
            }
            for change in ControllerChange.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                _ = try await fixture.beginHeldFailingCompaction()
                switch change {
                case .replaced:
                    session.codexController = StartupTestCodexController(gatesStartup: false)
                case .removed:
                    session.codexController = nil
                case .replacedByOneRunningTheCompaction:
                    let replacement = StartupTestCodexController(gatesStartup: false)
                    for controller in [fixture.controller, replacement] {
                        session.codexController = controller
                        await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                            .turnStarted(turnID: "compaction-turn"),
                            session: session,
                            sourceController: controller
                        )
                    }
                    XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnKind, .unknown)
                }

                if change == .replacedByOneRunningTheCompaction {
                    try await fixture.releaseCompactionFailure(reporting: "Requested Codex context compaction.")
                } else {
                    try await fixture.releaseCompactionFailure()
                }

                let result = fixture.viewModel.submitUserTurn(text: "sent after the failed request", tabID: fixture.tabID)
                if change == .replacedByOneRunningTheCompaction {
                    XCTAssertEqual(result, .blocked(message: compactionRefusal), "\(change)")
                    XCTAssertTrue(session.runState.isActive, "\(change)")
                } else {
                    XCTAssertEqual(result, .submitted, "\(change)")
                    if let ticket = session.unresolvedStartupTicket {
                        fixture.cleanup.tickets.append(ticket)
                    }
                }
            }
        }

        /// A compaction request that times out leaves it open whether Codex compacts. While Codex reports
        /// the compaction's turn, in an event or when its thread is read, the chat keeps refusing messages
        /// until that turn ends. Otherwise the chat reports the failure and takes messages at once, also
        /// when the turn ended while the thread was being read. The next message reaches only a new Codex
        /// process, once, although the old one reports a start while that message waits to be sent.
        func testTimedOutRequestKeepsRefusingOnlyWhileCodexReportsTheCompaction() async throws {
            enum Evidence: CaseIterable {
                case startEvent
                case startEventWithoutID
                case runningThread
                case runningThreadWithoutTurnID
                case turnEndedDuringTheRead
                case unreadableThread
                case idleThread
            }
            let timeout = CodexAppServerClient.ClientError.requestFailed(.init(
                method: "thread/compact/start",
                code: nil,
                message: "Request timed out after 120.0s",
                data: nil
            ))
            for evidence in Evidence.allCases {
                let isReported = switch evidence {
                case .startEvent, .startEventWithoutID, .runningThread: true
                case .runningThreadWithoutTurnID, .turnEndedDuringTheRead, .unreadableThread, .idleThread: false
                }
                let replacement = StartupTestCodexController(gatesStartup: false)
                let fixture = makeFixture(
                    gatedReadinessCalls: isReported ? [] : [1],
                    replacementController: replacement
                )
                let session = fixture.session
                let coordinator = fixture.viewModel.test_codexCoordinator
                _ = try await fixture.beginHeldFailingCompaction(error: timeout)
                let turnID = evidence == .startEventWithoutID ? nil : "compaction-turn"
                switch evidence {
                case .startEvent, .startEventWithoutID:
                    await coordinator.test_handleCodexNativeEvent(
                        .turnStarted(turnID: turnID),
                        session: session,
                        sourceController: fixture.controller
                    )
                case .runningThread:
                    fixture.controller.snapshotActiveTurnID = turnID
                case .runningThreadWithoutTurnID:
                    fixture.controller.snapshotIsActiveWithoutTurnID = true
                case .turnEndedDuringTheRead:
                    let answer = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(answer)
                    fixture.controller.snapshotActiveTurnID = turnID
                    fixture.controller.snapshotHold = answer
                    fixture.controller.compactHold?.release()
                    try await eventually { answer.isWaiting }
                    await coordinator.test_handleCodexNativeEvent(
                        .turnCompleted(turnID: turnID, status: .completed),
                        session: session,
                        sourceController: fixture.controller
                    )
                    answer.release()
                case .unreadableThread:
                    fixture.controller.snapshotError = timeout
                case .idleThread:
                    break
                }

                try await fixture.releaseCompactionFailure(
                    reporting: isReported
                        ? "Requested Codex context compaction."
                        : "Codex context compaction failed: Request timed out after 120.0s"
                )
                if isReported {
                    XCTAssertEqual(
                        fixture.viewModel.submitUserTurn(text: "sent while Codex compacts", tabID: fixture.tabID),
                        .blocked(message: compactionRefusal),
                        "\(evidence)"
                    )
                    await coordinator.test_handleCodexNativeEvent(
                        .turnCompleted(turnID: turnID, status: .completed),
                        session: session,
                        sourceController: fixture.controller
                    )
                }
                try await fixture.awaitCompletedTurn()

                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "sent afterward", tabID: fixture.tabID),
                    .submitted,
                    "\(evidence)"
                )
                if let ticket = session.unresolvedStartupTicket {
                    fixture.cleanup.tickets.append(ticket)
                }
                if !isReported {
                    try await eventually { fixture.readiness.isWaiting(1) }
                    await coordinator.test_handleCodexNativeEvent(
                        .turnStarted(turnID: "compaction-turn"),
                        session: session,
                        sourceController: fixture.controller
                    )
                    fixture.readiness.release(1, ready: true)
                }
                let receiver = isReported ? fixture.controller : replacement
                try await eventually { receiver.startUserTurnTexts.count == 1 }
                XCTAssertEqual(
                    fixture.controller.startUserTurnTexts.count + replacement.startUserTurnTexts.count,
                    1,
                    "\(evidence)"
                )
                XCTAssertTrue(session.codexFallbackQueue.isEmpty, "\(evidence)")
            }
        }

        /// When a chat's Codex process ends during a run, the run fails at once and says so. What had
        /// arrived stays, a question that the process asked closes, a queued message goes back to the message
        /// box, and no process starts by itself.
        /// The next message resumes the same thread in a new process.
        func testCodexProcessEndingFailsItsRunAndTheNextMessageResumesTheThread() async throws {
            enum Work: CaseIterable {
                case reply
                case openQuestion
                case queuedMessage
                case compaction
            }
            for work in Work.allCases {
                let replacement = StartupTestCodexController(gatesStartup: false)
                let fixture = makeFixture(replacementController: replacement)
                let session = fixture.session
                let events = AsyncStream<CodexNativeSessionController.Event>.makeStream()
                fixture.controller.liveEvents = events
                if work == .compaction {
                    session.codexConversationID = "startup-ticket-test"
                    XCTAssertEqual(
                        fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                        .submittedControlPlaneCommand
                    )
                    try await eventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
                } else {
                    let first = try fixture.submit("first")
                    try await startupTestJoin(first.task)
                }
                events.continuation.yield(.turnStarted(turnID: "interrupted-turn"))
                if work == .reply {
                    events.continuation.yield(.assistantDelta("partial reply"))
                } else if work == .openQuestion {
                    events.continuation.yield(.approvalRequest(AgentApprovalRequest(
                        requestID: .codex(.int(7)),
                        method: "item/commandExecution/requestApproval",
                        kind: .commandExecution,
                        threadID: "startup-ticket-test",
                        turnID: "interrupted-turn",
                        itemID: "command"
                    )))
                    try await eventually { session.pendingApproval != nil }
                } else if work == .queuedMessage {
                    try await eventually { session.codexAuthoritativeActiveTurn != nil }
                    fixture.controller.steerError = turnIsNotSteerable
                    XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "queued", tabID: fixture.tabID), .submitted)
                    try await eventually { !session.codexFallbackQueue.isEmpty }
                }

                fixture.controller.loseTransport()
                let runEnded = await startupTestWaitBounded {
                    !session.runState.isActive && session.activeRunOwnership == nil && !session.terminalCommitInProgress
                }
                XCTAssertTrue(runEnded, "\(work): the run went on without its process")
                XCTAssertEqual(session.runState, .failed, "\(work)")
                XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .processCrash, "\(work)")
                XCTAssertEqual(
                    // The message that comes back has an error of its own above this one.
                    work == .queuedMessage ? Array(fixture.errorTexts.suffix(1)) : fixture.errorTexts,
                    ["Codex's process ended before it finished. The conversation is kept. Send a message to continue."],
                    "\(work)"
                )
                XCTAssertEqual(session.draftText, work == .queuedMessage ? "queued" : "", "\(work)")
                XCTAssertNil(session.pendingApproval, "\(work)")
                XCTAssertEqual(session.items.contains { $0.text == "partial reply" }, work == .reply, "\(work)")
                XCTAssertEqual(replacement.startOrResumeCount, 0, "\(work): a process started without a message")
                guard runEnded else { continue }

                _ = try fixture.submit("after the process ended")
                try await eventually { replacement.startUserTurnTexts == ["after the process ended"] }
                XCTAssertEqual(
                    replacement.startOrResumeTargets.map { $0?.conversationID },
                    ["startup-ticket-test"],
                    "\(work)"
                )
            }
        }

        /// When a compaction's turn stops reporting and the watchdog finds the thread idle, the run takes
        /// the result of the compaction's own turn, and the chat then shows that its context was
        /// compacted. An earlier turn's success doesn't count, and neither does any result when Codex never
        /// gave the compaction's turn an ID. The run then fails with an error. It also ends when the Agent
        /// Mode view disappears while the watchdog reconnects.
        func testStalledCompactionTakesOnlyTheResultOfItsOwnTurn() async throws {
            enum LatestTurn: CaseIterable {
                case compaction
                case earlierTurn
                case unknownToTheApp
            }
            for latest in LatestTurn.allCases {
                let fixture = makeFixture(
                    codexStallWatchdogPollIntervalNanos: 10_000_000,
                    codexStallWatchdogProbeThreshold: 60,
                    codexStallWatchdogRecoveryThreshold: 60
                )
                let session = fixture.session
                session.codexConversationID = "startup-ticket-test"
                fixture.controller.snapshotLatestTurnStatus = .completed
                fixture.controller.snapshotLatestTerminalTurnID = latest == .earlierTurn ? "earlier-turn" : "compaction-turn"
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand
                )
                try await eventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
                await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                    .turnStarted(turnID: latest == .unknownToTheApp ? nil : "compaction-turn"),
                    session: session,
                    sourceController: fixture.controller
                )

                let snapshotHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(snapshotHold)
                fixture.controller.snapshotHold = snapshotHold
                try await startupTestLetWatchdogRecover(session)
                try await eventually { snapshotHold.isWaiting }
                fixture.viewModel.setAgentModeActive(false)
                snapshotHold.release()
                try await eventually {
                    // Whichever watchdog covers the run now finds it silent, and doesn't wait for its second probe.
                    session.codexWatchdogState.lastProgressAt = .distantPast
                    session.codexWatchdogState.suppressUntil = nil
                    return !session.runState.isActive && session.activeRunOwnership == nil && !session.terminalCommitInProgress
                }

                XCTAssertEqual(session.runState, latest == .compaction ? .completed : .failed, "\(latest)")
                XCTAssertEqual(session.contextCompactedAt != nil, latest == .compaction, "\(latest)")
                XCTAssertEqual(fixture.errorTexts.count, latest == .compaction ? 0 : 1, "\(latest)")
            }
        }

        /// A reconnect that fails while a compaction runs can leave no controller. When it also
        /// leaves no run ID, Stop in the composer can't target the run, so the failed reconnect ends
        /// the compaction, reporting its error once. When the run ID survives, Stop is offered and
        /// ends it. Either way the chat takes messages again.
        func testFailedReconnectDuringACompactionLeavesAWayToReopenTheChat() async throws {
            enum ReconnectFailure: CaseIterable {
                case resumeTimedOut
                case controllerUnusable
            }
            for failure in ReconnectFailure.allCases {
                let fixture = makeFixture()
                let session = fixture.session
                startupTestInstallRestoredState(
                    on: session,
                    items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                    persistedRunState: .completed
                )
                session.codexConversationID = "startup-ticket-test"
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand
                )
                try await eventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
                XCTAssertTrue(session.runState.isActive)

                // Opening the chat reconnects the run's Codex session, and that reconnect fails.
                session.codexNeedsReconnect = true
                switch failure {
                case .resumeTimedOut:
                    fixture.controller.scriptedStarts = [.requestTimeout(method: "thread/resume")]
                case .controllerUnusable:
                    fixture.controller.startupError = CodexSessionControllerError.invalidLifecycleState("terminated")
                }
                _ = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID, reconnectActiveProviders: true)
                fixture.controller.startupError = nil
                XCTAssertNil(session.codexController, "\(failure)")

                switch failure {
                case .resumeTimedOut:
                    try await eventually {
                        !session.runState.isActive && session.activeRunOwnership == nil && !session.terminalCommitInProgress
                    }
                    XCTAssertEqual(session.runState, .failed)
                    XCTAssertEqual(fixture.errorTexts.count, 1, "\(fixture.errorTexts)")
                case .controllerUnusable:
                    let cancelTarget = try XCTUnwrap(
                        fixture.viewModel.makeComposerProps(tabID: fixture.tabID).cancelTarget,
                        "Stop was not offered"
                    )
                    let cancelled = await fixture.viewModel.cancelAgentRun(target: cancelTarget)
                    XCTAssertTrue(cancelled)
                }

                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "sent after the failed reconnect", tabID: fixture.tabID),
                    .submitted,
                    "\(failure)"
                )
                if let ticket = session.unresolvedStartupTicket {
                    fixture.cleanup.tickets.append(ticket)
                }
            }
        }

        /// A composer draft that a refused send must leave in place.
        private struct RefusedDraft {
            let message: String
            let image: AgentImageAttachment
            let taggedFile: AgentTaggedFileAttachment
            let workflow: AgentWorkflowDefinition

            @MainActor
            func stage(on session: AgentModeViewModel.TabSession) {
                session.pendingImageAttachments = [image]
                session.pendingTaggedFileAttachments = [taggedFile]
                session.selectedWorkflow = workflow
            }
        }

        /// Sends the draft from the composer and as an MCP dispatch, and `/goal show` and `/compact`
        /// from the composer. Each must be refused with the compaction text and leave the transcript,
        /// the composer, the startup ticket, and the fallback queue as they were. The transcript
        /// matters most: a hydration that finds the item revision changed is dropped.
        private func assertSendsAreRefused(
            _ draft: RefusedDraft,
            on fixture: Fixture,
            at point: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let session = fixture.session
            let itemIDs = session.items.map(\.id)
            let itemsRevision = session.sourceItemsRevision
            for text in [draft.message, "/goal show", "/compact"] {
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: text, tabID: fixture.tabID),
                    .blocked(message: compactionRefusal),
                    "\(point): \(text)",
                    file: file,
                    line: line
                )
            }
            do {
                _ = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: draft.message,
                    allowStartingRun: true
                )
                XCTFail("\(point): the MCP dispatch was accepted", file: file, line: line)
            } catch let MCPError.invalidParams(message) {
                XCTAssertEqual(message, compactionRefusal, point, file: file, line: line)
            }
            XCTAssertEqual(session.items.map(\.id), itemIDs, point, file: file, line: line)
            XCTAssertEqual(session.sourceItemsRevision, itemsRevision, point, file: file, line: line)
            XCTAssertEqual(session.pendingImageAttachments, [draft.image], point, file: file, line: line)
            XCTAssertEqual(session.pendingTaggedFileAttachments, [draft.taggedFile], point, file: file, line: line)
            XCTAssertEqual(session.selectedWorkflow?.id, draft.workflow.id, point, file: file, line: line)
            XCTAssertNil(session.unresolvedStartupTicket, point, file: file, line: line)
            XCTAssertTrue(session.codexFallbackQueue.isEmpty, point, file: file, line: line)
            XCTAssertNil(session.codexFallbackDispatchInFlight, point, file: file, line: line)
            XCTAssertEqual(fixture.controller.startUserTurnTexts, [], point, file: file, line: line)
            XCTAssertEqual(fixture.controller.steerUserTurnTexts, [], point, file: file, line: line)
        }

        /// The `/goal` objective bubble is a local echo of a control-plane command, not a run
        /// submission, so it does not hide the previous run's recorded result.
        func testControlPlaneEchoDoesNotDisplaceThePreviousCompletion() async throws {
            let fixture = makeFixture()
            startupTestInstallRestoredState(
                on: fixture.session,
                items: [.user("earlier", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .idle
            )
            fixture.session.transcript.turns[fixture.session.transcript.turns.count - 1].terminalState = .completed
            try await fixture.activateMCPControl(startPending: false)

            fixture.session.appendItem(.user(
                "ship the release",
                codexGoalMode: AgentCodexGoalModeMetadata(action: .setObjective),
                isLocalControlPlaneEcho: true
            ))

            XCTAssertEqual(fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status, .completed)
        }

        func testNonCodexLiveAndTerminalStatusesAreUnchanged() async throws {
            let fixture = makeFixture()
            fixture.session.selectedAgent = .claudeCode
            startupTestInstallRestoredState(
                on: fixture.session,
                items: [.user("claude task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                persistedRunState: .completed
            )
            try await fixture.activateMCPControl(startPending: false)

            let cases: [(AgentSessionRunState, AgentRunMCPSnapshot.Status)] = [
                (.completed, .completed),
                (.failed, .failed),
                (.cancelled, .cancelled),
                (.running, .running),
                (.waitingForUser, .waitingForInput),
                (.waitingForQuestion, .waitingForInput),
                (.waitingForApproval, .waitingForInput)
            ]
            for (runState, expected) in cases {
                fixture.session.runState = runState
                XCTAssertEqual(
                    fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.status,
                    expected,
                    runState.rawValue
                )
            }
            fixture.session.runState = .completed
        }

        /// Deactivation suspends at the approval store before it removes the control context; while
        /// it is held there the session is still under control with its queued start, so neither
        /// the live nor the stored snapshot reads as a failure nobody recorded.
        func testDeactivatingAPendingStartNeverShowsAnUnrecordedFailure() async throws {
            let fixture = makeFixture()
            let registration = try await fixture.activateMCPControl(startPending: true)
            let session = fixture.session
            let viewModel = fixture.viewModel
            let sessionID = fixture.sessionID
            let approvalRestoreHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(approvalRestoreHold)
            viewModel.test_beforeMCPDeactivationAutoEditRestore = { await approvalRestoreHold.wait() }
            let deactivation = Task { await viewModel.mcpDeactivateControlContext(sessionID: sessionID) }
            fixture.cleanup.join(deactivation)
            try await eventually { approvalRestoreHold.isWaiting }

            XCTAssertNotNil(session.mcpControlContext, "the deactivation removed the context before it suspended")
            XCTAssertEqual(viewModel.mcpSnapshot(sessionID: sessionID)?.status, .running)
            viewModel.publishMCPStateChange(for: session)
            let storedWhileHeld = try await storeSnapshot(for: registration) { $0 != nil }
            XCTAssertEqual(storedWhileHeld?.status, .running)

            approvalRestoreHold.release()
            try await startupTestJoin(deactivation)
            XCTAssertNil(session.mcpControlContext)
            XCTAssertFalse(session.mcpFollowUpRunPending)
        }

        // MARK: - Store-backed waits

        /// A caller waiting through the store sees nothing terminal while a start is held at
        /// readiness, and the completed result once the run finishes.
        func testWaitingCallerSeesOnlyTheCompletedResultOfASuccessfulStart() async throws {
            let fixture = makeFixture(gatedReadinessCalls: [1])
            let registration = try await fixture.activateMCPControl(startPending: true)
            let cursor = try XCTUnwrap(fixture.viewModel.mcpWaitCursor(sessionID: fixture.sessionID))
            let waiter = StoreWaitOutcome()
            let waitTask = Task { @MainActor in
                waiter.snapshot = await Self.waitForActionableSnapshot(from: cursor)
                waiter.finished = true
            }
            // The waiter would otherwise hold teardown for its full timeout.
            fixture.cleanup.releases.append { waitTask.cancel() }
            fixture.cleanup.join(waitTask)

            _ = try fixture.submit("hello")
            try await eventually { fixture.readiness.isWaiting(1) }
            // Publish an observation of the held start. The store keeps a terminal snapshot against
            // later nonterminal ones, so once it holds this running snapshot, no terminal result
            // reached it or its waiter.
            fixture.viewModel.publishMCPStateChange(for: fixture.session)
            let storedWhileHeld = try await storeSnapshot(for: registration) { $0?.status == .running }
            XCTAssertEqual(storedWhileHeld?.status, .running)
            XCTAssertFalse(waiter.finished, "the waiting caller was woken by \(String(describing: waiter.snapshot?.status))")

            fixture.readiness.release(1, ready: true)
            try await eventually { fixture.controller.startUserTurnTexts == ["hello"] }
            try await fixture.completeActiveTurn(turnID: "hello-turn")

            try await eventually { waiter.finished }
            XCTAssertEqual(waiter.snapshot?.status, .completed)
            let stored = await AgentRunSessionStore.snapshot(for: registration)
            XCTAssertEqual(stored?.status, .completed)
        }

        /// "Interview first" is one switch per window. An agent's message in another chat doesn't get
        /// the instructions and leaves the switch on for the user's own first message.
        func testInterviewFirstWaitsForTheUsersOwnMessage() async throws {
            let usersController = StartupTestCodexController(gatesStartup: false)
            let fixture = makeFixture(replacementController: usersController)
            let viewModel = fixture.viewModel
            let usersChat = startupTestCodexSession()
            viewModel.test_installLiveSession(usersChat)
            viewModel.setInterviewFirst(true)

            _ = try await fixture.activateMCPControl(startPending: true)
            _ = try fixture.submit("the agent's task")
            try await eventually { fixture.controller.startUserTurnTexts.count == 1 }
            XCTAssertEqual(fixture.controller.startUserTurnTexts, ["the agent's task"])
            XCTAssertTrue(viewModel.interviewFirst)
            try await fixture.completeActiveTurn(turnID: "agent-turn")

            XCTAssertEqual(viewModel.submitUserTurn(text: "my own task", tabID: usersChat.tabID), .submitted)
            try await fixture.cleanup.tickets.append(XCTUnwrap(usersChat.unresolvedStartupTicket))
            try await eventually { usersController.startUserTurnTexts.count == 1 }
            let sent = try XCTUnwrap(usersController.startUserTurnTexts.first)
            XCTAssertEqual(sent.components(separatedBy: "<interview_first>").count, 2, sent)
            XCTAssertTrue(sent.hasSuffix("my own task"), sent)
            XCTAssertFalse(viewModel.interviewFirst)
            await viewModel.cancelAgentRun(tabID: usersChat.tabID, completion: .terminalTeardownCompleted)
        }

        func testMCPConfigureAndPickerRejectProviderChangeWhileCodexStartIsQueued() async throws {
            try await assertProviderChangeRejectedWhileStartIsPending(hold: .codexDispatchGate)
        }

        func testMCPConfigureAndPickerRejectProviderChangeWhileClaudeStartIsHeldBeforeRunner() async throws {
            try await assertProviderChangeRejectedWhileStartIsPending(hold: .claudeBeforeRunner)
        }

        func testMCPConfigureAndPickerRejectClaudeFamilyChangeWhileStartIsPending() async throws {
            try await assertProviderChangeRejectedWhileStartIsPending(
                hold: .claudeBeforeRunner,
                otherAgent: .claudeCodeGLM,
                deferProviderLockUntilSend: false
            )
        }

        func testSelectAgentAndModelLeavesPendingStartOnItsAcceptedAgentAndModel() async throws {
            let fixture = makeFixture()
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel = fixture.viewModel] in
                viewModel?.test_setCurrentTabIDOverride(nil)
            }
            fixture.session.selectedModelRaw = AgentModel.gpt54High.rawValue
            fixture.session.selectedReasoningEffortRaw = CodexReasoningEffort.high.rawValue
            fixture.viewModel.applySessionToBindings(fixture.session)

            let occupying = fixture.session.codexDispatchSerialGate.issueTicket()
            fixture.cleanup.releases.append {
                fixture.session.codexDispatchSerialGate.cancel(occupying)
            }
            let startup = try fixture.submit("queued start")
            let dispatchGateTicket = try XCTUnwrap(startup.dispatchGateTicket)
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: dispatchGateTicket) }
            XCTAssertTrue(fixture.session.hasPendingStartup)

            let originalAgent = fixture.session.selectedAgent
            let originalModel = fixture.session.selectedModelRaw
            let originalEffort = fixture.session.selectedReasoningEffortRaw
            XCTAssertEqual(originalAgent, .codexExec)
            XCTAssertEqual(originalModel, AgentModel.gpt54High.rawValue)
            fixture.viewModel.selectAgentAndModel(
                agent: .claudeCode,
                rawModel: AgentModel.claudeSonnet.rawValue
            )
            XCTAssertEqual(fixture.session.selectedAgent, originalAgent)
            XCTAssertEqual(fixture.session.selectedModelRaw, originalModel)
            XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, originalEffort)

            fixture.session.codexDispatchSerialGate.cancel(occupying)
            try await eventually { fixture.controller.startUserTurnTexts == ["queued start"] }
            XCTAssertEqual(fixture.session.selectedAgent, originalAgent)
            XCTAssertEqual(fixture.session.selectedModelRaw, originalModel)
            XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, originalEffort)
            try await eventually { !fixture.session.hasPendingStartup }
            try await fixture.completeActiveTurn(turnID: "queued-start-turn")
            try await startupTestJoin(startup.task)
        }

        func testMCPConfigureRejectsWhenStartArrivesDuringSelectionCommit() async throws {
            let fixture = makeFixture()
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel = fixture.viewModel] in
                viewModel?.test_setCurrentTabIDOverride(nil)
                viewModel?.test_beforeMCPSelectionCommit = nil
            }
            fixture.viewModel.applySessionToBindings(fixture.session)
            let recorder = StartupTestPublicationRecorder()
            recorder.install(on: fixture.viewModel)
            _ = try await fixture.activateMCPControl(startPending: true)

            let occupying = fixture.session.codexDispatchSerialGate.issueTicket()
            fixture.cleanup.releases.append {
                fixture.session.codexDispatchSerialGate.cancel(occupying)
            }
            let commitGate = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(commitGate)
            fixture.viewModel.test_beforeMCPSelectionCommit = { await commitGate.wait() }
            let capturedPermissionProfile = fixture.session.permissionProfile
            let capturedCodexController = fixture.session.codexController.map { ObjectIdentifier($0) }
            let capturedCodexGeneration = fixture.session.codexControllerGeneration

            let configureTask = Task { @MainActor in
                try await fixture.viewModel.mcpConfigureSession(
                    tabID: fixture.tabID,
                    agentRaw: AgentProviderKind.claudeCode.rawValue,
                    modelRaw: nil,
                    reasoningEffortRaw: nil
                )
            }
            try await eventually { commitGate.isWaiting }

            let startup = try fixture.submit("queued start")
            let dispatchGateTicket = try XCTUnwrap(startup.dispatchGateTicket)
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: dispatchGateTicket) }
            XCTAssertTrue(fixture.session.hasPendingStartup)

            commitGate.release()
            do {
                try await configureTask.value
                XCTFail("mcpConfigureSession changed the agent after a start installed a ticket")
            } catch let error as MCPError {
                guard case let .invalidParams(message) = error else {
                    return XCTFail("Expected invalidParams, got \(error)")
                }
                XCTAssertEqual(message, AgentModeViewModel.startupPendingConfigureRejectionMessage)
            }
            XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
            XCTAssertEqual(fixture.session.permissionProfile, capturedPermissionProfile)
            XCTAssertEqual(fixture.session.codexController.map { ObjectIdentifier($0) }, capturedCodexController)
            XCTAssertEqual(fixture.session.codexControllerGeneration, capturedCodexGeneration)

            fixture.session.codexDispatchSerialGate.cancel(occupying)
            try await eventually { fixture.controller.startUserTurnTexts == ["queued start"] }
            try await eventually { !fixture.session.hasPendingStartup }
            XCTAssertFalse(
                fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
            )
            try await fixture.completeActiveTurn(turnID: "queued-start-turn")
            try await eventually { recorder.revisions.count == 1 }
            try await startupTestJoin(startup.task)
            XCTAssertEqual(recorder.revisions.first?.terminalState, .completed)
        }

        func testResolvingStartupInABackgroundTabLeavesTheCurrentTabPublishedComposerUnchanged() async throws {
            let fixture = makeFixture()
            let sessionB = startupTestCodexSession()
            fixture.viewModel.test_installLiveSession(sessionB)
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel = fixture.viewModel] in
                viewModel?.test_setCurrentTabIDOverride(nil)
            }
            fixture.viewModel.applySessionToBindings(fixture.session)

            let occupying = fixture.session.codexDispatchSerialGate.issueTicket()
            fixture.cleanup.releases.append {
                fixture.session.codexDispatchSerialGate.cancel(occupying)
            }
            let startup = try fixture.submit("queued start")
            let dispatchGateTicket = try XCTUnwrap(startup.dispatchGateTicket)
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: dispatchGateTicket) }
            XCTAssertTrue(fixture.session.hasPendingStartup)
            XCTAssertTrue(fixture.viewModel.ui.composer.props.isAgentPickerDisabledForPendingStartup)

            fixture.viewModel.test_setCurrentTabIDOverride(sessionB.tabID)
            fixture.viewModel.applySessionToBindings(sessionB)
            let publishedWhileB = fixture.viewModel.ui.composer.props
            XCTAssertEqual(publishedWhileB.currentTabID, sessionB.tabID)
            XCTAssertFalse(publishedWhileB.isAgentPickerDisabledForPendingStartup)

            fixture.session.codexDispatchSerialGate.cancel(occupying)
            try await eventually { fixture.controller.startUserTurnTexts == ["queued start"] }
            try await eventually { !fixture.session.hasPendingStartup }
            XCTAssertEqual(fixture.viewModel.ui.composer.props, publishedWhileB)
            XCTAssertEqual(fixture.viewModel.ui.composer.props.currentTabID, sessionB.tabID)
            XCTAssertFalse(fixture.viewModel.ui.composer.props.isAgentPickerDisabledForPendingStartup)

            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.viewModel.applySessionToBindings(fixture.session)
            XCTAssertEqual(fixture.viewModel.ui.composer.props.currentTabID, fixture.tabID)
            XCTAssertFalse(fixture.viewModel.ui.composer.props.isAgentPickerDisabledForPendingStartup)

            try await fixture.completeActiveTurn(turnID: "queued-start-turn")
            try await startupTestJoin(startup.task)
        }

        func testMCPConfigureAndPickerRejectProviderChangeWhileStartAwaitsHydration() async throws {
            let fixture = makeFixture()
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel = fixture.viewModel] in
                viewModel?.test_setCurrentTabIDOverride(nil)
            }
            fixture.viewModel.applySessionToBindings(fixture.session)
            // Lets the post-start configure check succeed once the start is done.
            fixture.session.pendingHandoff.defersProviderLockUntilSend = true
            let recorder = StartupTestPublicationRecorder()
            recorder.install(on: fixture.viewModel)
            _ = try await fixture.activateMCPControl(startPending: true)

            let occupying = fixture.session.codexDispatchSerialGate.issueTicket()
            fixture.cleanup.releases.append {
                fixture.session.codexDispatchSerialGate.cancel(occupying)
            }
            let hydration = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(hydration)
            fixture.session.hasLoadedPersistedState = false
            fixture.session.persistedLoadTask = Task { @MainActor in
                await hydration.wait()
                fixture.session.hasLoadedPersistedState = true
            }

            let startup = try fixture.submit("queued start")
            try await eventually { hydration.isWaiting }
            XCTAssertTrue(fixture.session.hasPendingStartup)
            XCTAssertTrue(
                fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
            )
            fixture.viewModel.selectedAgent = .claudeCode
            XCTAssertEqual(fixture.viewModel.selectedAgent, .codexExec)
            XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
            let capturedModel = fixture.session.selectedModelRaw

            let configureTask = Task { @MainActor in
                try await fixture.viewModel.mcpConfigureSession(
                    tabID: fixture.tabID,
                    agentRaw: AgentProviderKind.claudeCode.rawValue,
                    modelRaw: "rejected-while-starting",
                    reasoningEffortRaw: "high"
                )
            }
            hydration.release()
            do {
                try await configureTask.value
                XCTFail("mcpConfigureSession changed the agent while a start was pending hydration")
            } catch let error as MCPError {
                guard case let .invalidParams(message) = error else {
                    return XCTFail("Expected invalidParams, got \(error)")
                }
                XCTAssertEqual(message, AgentModeViewModel.startupPendingConfigureRejectionMessage)
            }
            XCTAssertEqual(fixture.session.selectedAgent, .codexExec)
            XCTAssertEqual(fixture.session.selectedModelRaw, capturedModel)

            try await eventually { startup.dispatchGateTicket != nil }
            let dispatchGateTicket = try XCTUnwrap(startup.dispatchGateTicket)
            try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: dispatchGateTicket) }
            fixture.session.codexDispatchSerialGate.cancel(occupying)
            try await eventually { fixture.controller.startUserTurnTexts == ["queued start"] }
            try await eventually { !fixture.session.hasPendingStartup }
            XCTAssertFalse(
                fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
            )
            try await fixture.completeActiveTurn(turnID: "queued-start-turn")
            try await eventually { recorder.revisions.count == 1 }
            try await startupTestJoin(startup.task)
            XCTAssertEqual(recorder.revisions.first?.terminalState, .completed)
        }

        private enum PendingStartHold {
            case codexDispatchGate
            case claudeBeforeRunner
        }

        /// A pending start must keep its accepted agent: configure throws `startup_pending`
        /// without writing settings, and a picker assignment is restored.
        private func assertProviderChangeRejectedWhileStartIsPending(
            hold: PendingStartHold,
            otherAgent: AgentProviderKind? = nil,
            deferProviderLockUntilSend: Bool = true
        ) async throws {
            let claudeController: StartupTestClaudeController? = hold == .claudeBeforeRunner
                ? StartupTestClaudeController()
                : nil
            let fixture = makeFixture(
                selectedAgent: hold == .claudeBeforeRunner ? .claudeCode : .codexExec,
                claudeController: claudeController
            )
            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            fixture.cleanup.releases.append { [weak viewModel = fixture.viewModel] in
                viewModel?.test_setCurrentTabIDOverride(nil)
                viewModel?.test_beforeStartMessageAugmentation = nil
                viewModel?.test_agentAvailabilityForRunOverride = nil
            }
            fixture.viewModel.applySessionToBindings(fixture.session)
            // After the start completes, first-message lock would hide later configure
            // success unless this start is allowed to send before the lock applies.
            fixture.session.pendingHandoff.defersProviderLockUntilSend = deferProviderLockUntilSend
            let originalAgent = fixture.session.selectedAgent
            let otherAgent = otherAgent ?? (originalAgent == .codexExec ? .claudeCode : .codexExec)
            XCTAssertEqual(fixture.viewModel.selectedAgent, originalAgent)

            let recorder = StartupTestPublicationRecorder()
            recorder.install(on: fixture.viewModel)
            _ = try await fixture.activateMCPControl(startPending: true)

            let occupying: UInt64?
            let holdGate: StartupTestHeldGate?
            switch hold {
            case .codexDispatchGate:
                let ticket = fixture.session.codexDispatchSerialGate.issueTicket()
                occupying = ticket
                holdGate = nil
                fixture.cleanup.releases.append {
                    fixture.session.codexDispatchSerialGate.cancel(ticket)
                }
            case .claudeBeforeRunner:
                occupying = nil
                let gate = StartupTestHeldGate()
                holdGate = gate
                fixture.cleanup.heldGates.append(gate)
                fixture.viewModel.test_beforeStartMessageAugmentation = { _ in await gate.wait() }
            }

            let startup = try fixture.submit("queued start")
            switch hold {
            case .codexDispatchGate:
                let dispatchGateTicket = try XCTUnwrap(startup.dispatchGateTicket)
                try await eventually { fixture.session.codexDispatchSerialGate.test_hasWaiter(for: dispatchGateTicket) }
            case .claudeBeforeRunner:
                try await eventually { holdGate?.isWaiting == true }
            }
            XCTAssertTrue(fixture.session.hasPendingStartup)
            XCTAssertTrue(
                fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
            )

            let capturedAgent = fixture.session.selectedAgent
            let capturedModel = fixture.session.selectedModelRaw
            let capturedEffort = fixture.session.selectedReasoningEffortRaw
            do {
                try await fixture.viewModel.mcpConfigureSession(
                    tabID: fixture.tabID,
                    agentRaw: otherAgent.rawValue,
                    modelRaw: "rejected-while-starting",
                    reasoningEffortRaw: "high"
                )
                XCTFail("mcpConfigureSession changed the agent while a start was pending")
            } catch let error as MCPError {
                guard case let .invalidParams(message) = error else {
                    return XCTFail("Expected invalidParams, got \(error)")
                }
                XCTAssertEqual(message, AgentModeViewModel.startupPendingConfigureRejectionMessage)
            }
            XCTAssertEqual(fixture.session.selectedAgent, capturedAgent)
            XCTAssertEqual(fixture.session.selectedModelRaw, capturedModel)
            XCTAssertEqual(fixture.session.selectedReasoningEffortRaw, capturedEffort)
            XCTAssertEqual(fixture.viewModel.selectedAgent, capturedAgent)

            fixture.viewModel.selectedAgent = otherAgent
            XCTAssertEqual(fixture.viewModel.selectedAgent, originalAgent)
            XCTAssertEqual(fixture.session.selectedAgent, originalAgent)

            switch hold {
            case .codexDispatchGate:
                try fixture.session.codexDispatchSerialGate.cancel(XCTUnwrap(occupying))
            case .claudeBeforeRunner:
                holdGate?.release()
            }

            switch hold {
            case .codexDispatchGate:
                try await eventually { fixture.controller.startUserTurnTexts == ["queued start"] }
                try await eventually { !fixture.session.hasPendingStartup }
                XCTAssertFalse(
                    fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
                )
                try await fixture.completeActiveTurn(turnID: "queued-start-turn")
            case .claudeBeforeRunner:
                let claude = try XCTUnwrap(claudeController)
                try await eventually { await claude.sentTextCount() == 1 }
                let sent = await claude.sentTexts()
                XCTAssertTrue(sent.contains { $0.contains("queued start") }, "\(sent)")
                XCTAssertFalse(fixture.session.hasPendingStartup)
                XCTAssertFalse(
                    fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
                )
                // The Claude runner waits for MCP routing after send and before it
                // subscribes to events. Signal routed so consumeEvents can start.
                try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
                await claude.finishTurn()
            }

            try await eventually { recorder.revisions.count == 1 }
            try await startupTestJoin(startup.task)
            XCTAssertEqual(recorder.revisions.count, 1)
            XCTAssertEqual(recorder.revisions.first?.terminalState, .completed)
            XCTAssertFalse(fixture.session.hasPendingStartup)
            XCTAssertFalse(
                fixture.viewModel.makeComposerProps(tabID: fixture.tabID).isAgentPickerDisabledForPendingStartup
            )

            try await fixture.viewModel.mcpConfigureSession(
                tabID: fixture.tabID,
                agentRaw: otherAgent.rawValue,
                modelRaw: nil,
                reasoningEffortRaw: nil
            )
            XCTAssertEqual(fixture.session.selectedAgent, otherAgent)
            fixture.viewModel.applySessionToBindings(fixture.session)
            fixture.viewModel.selectedAgent = originalAgent
            XCTAssertEqual(fixture.session.selectedAgent, originalAgent)
        }

        /// Reads the store until its snapshot for `registration` satisfies `condition`, boundedly.
        private func storeSnapshot(
            for registration: AgentRunSessionStore.Registration,
            file: StaticString = #filePath,
            line: UInt = #line,
            until condition: @escaping (AgentRunMCPSnapshot?) -> Bool
        ) async throws -> AgentRunMCPSnapshot? {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let snapshot = await AgentRunSessionStore.snapshot(for: registration)
                if condition(snapshot) {
                    return snapshot
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTFail("the store never reached the expected snapshot", file: file, line: line)
            return await AgentRunSessionStore.snapshot(for: registration)
        }

        /// The store loop `agent_run wait` runs: follow related epoch advances until a snapshot a
        /// caller acts on arrives, or give up with nil.
        private static func waitForActionableSnapshot(
            from initialCursor: AgentRunSessionStore.WaitCursor
        ) async -> AgentRunMCPSnapshot? {
            var cursor = initialCursor
            while !Task.isCancelled {
                switch await AgentRunSessionStore.waitUntilInteresting(cursor: cursor, timeoutSeconds: 30) {
                case let .snapshotReady(snapshot):
                    return snapshot
                case let .noteworthySnapshot(wake):
                    if wake.snapshot.isActionableForMCPWait {
                        return wake.snapshot
                    }
                case let .epochAdvanced(epoch, kind):
                    guard kind != .unrelated else { return nil }
                    cursor = .init(registration: cursor.registration, epoch: epoch)
                case .terminalPublicationRejected, .timedOut, .expired, .cancelled:
                    return nil
                }
            }
            return nil
        }

        @MainActor
        private final class StoreWaitOutcome {
            var snapshot: AgentRunMCPSnapshot?
            var finished = false
        }

        /// A waiting `agent_run wait` caller learns of an idle session with no terminal evidence
        /// through the store, not only through a fresh read of the live snapshot.
        func testWaitingCallerReceivesTheUnrecordedFailureOfAnIdleSession() async throws {
            let waiter = try await makeStoreBackedWaiter()
            waiter.context.session.appendItem(.user("prompt that never ran"))
            await waiter.viewModel.prepareMCPWaitTrackingForRunStart(session: waiter.context.session)
            try await waiter.beginWaiting()

            waiter.viewModel.setMCPFollowUpRunPending(sessionID: waiter.context.sessionID, false)

            let result = try await waiter.result()
            XCTAssertEqual(result?["status"]?.stringValue, AgentRunMCPSnapshot.Status.failed.rawValue)
            XCTAssertEqual(result?["status_text"]?.stringValue, AgentModeViewModel.mcpUnrecordedTerminalStatusText)
            let stored = try await waiter.storedSnapshot()
            XCTAssertEqual(stored?.status, .failed)
        }

        /// An accepted start rejected before any runner exists reaches a caller already waiting on
        /// a freshly activated session, and the store keeps that failure.
        func testStartRejectedBeforeTheRunnerReachesAWaitingCallerOnAFreshActivation() async throws {
            let waiter = try await makeStoreBackedWaiter()
            try await waiter.beginWaiting()

            try waiter.submitRejectedAtTheRunGate("never reaches a runner")

            try await assertRejectedStartFailure(waiter)
        }

        /// The same rejection after a completed run on an earlier activation reports the new
        /// failure, not the earlier completion.
        func testStartRejectedBeforeTheRunnerReplacesACompletedEarlierEpoch() async throws {
            let waiter = try await makeStoreBackedWaiter()
            let viewModel = waiter.viewModel
            let session = waiter.context.session
            session.appendItem(.user("earlier", sequenceIndex: session.nextSequenceIndex))
            await viewModel.prepareMCPWaitTrackingForRunStart(session: session)
            let registration = try XCTUnwrap(viewModel.mcpRegistration(sessionID: waiter.context.sessionID))
            let epoch = try XCTUnwrap(session.mcpControlContext?.preparedEpoch)
            session.appendItem(.assistant("earlier answer", sequenceIndex: session.nextSequenceIndex))
            session.runState = .completed
            let completed = try XCTUnwrap(viewModel.mcpSnapshot(for: session, canonicalTerminalState: .completed))
            let publication = await AgentRunSessionStore.publishTerminal(
                AgentRunTerminalPublicationEnvelope(epoch: epoch, snapshot: completed),
                registration: registration,
                commitID: UUID(),
                successorKind: nil
            )
            guard case .accepted = publication else {
                return XCTFail("the earlier completion was not published: \(publication)")
            }
            try await viewModel.mcpActivateControlContext(
                forTabID: session.tabID,
                sessionID: waiter.context.sessionID,
                originatingConnectionID: nil,
                startPending: true
            )
            try await waiter.beginWaiting()

            try waiter.submitRejectedAtTheRunGate("follow-up that never reaches a runner")

            try await assertRejectedStartFailure(waiter)
        }

        private func assertRejectedStartFailure(
            _ waiter: StoreBackedWaiter,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let result = try await waiter.result(file: file, line: line)
            let errorText = try XCTUnwrap(
                waiter.context.session.items.last { $0.kind == .error }?.text,
                "the rejection left no visible error",
                file: file,
                line: line
            )
            XCTAssertEqual(result?["status"]?.stringValue, AgentRunMCPSnapshot.Status.failed.rawValue, file: file, line: line)
            XCTAssertEqual(result?["status_text"]?.stringValue, errorText, file: file, line: line)
            let stored = try await waiter.storedSnapshot()
            XCTAssertEqual(stored?.status, .failed, "the store kept no failure", file: file, line: line)
            XCTAssertEqual(stored?.statusText, errorText, file: file, line: line)
        }

        /// A real window's session under MCP control with an `agent_run wait` caller reading
        /// through `AgentRunMCPToolService` and the session store.
        private func makeStoreBackedWaiter() async throws -> StoreBackedWaiter {
            let waiter = try await StoreBackedWaiter.make()
            addTeardownBlock { @MainActor in await waiter.tearDown() }
            return waiter
        }

        /// A real window's session under MCP control with an `agent_run wait` caller reading
        /// through `AgentRunMCPToolService` and the session store.
        @MainActor
        private final class StoreBackedWaiter {
            let context: AgentRunMCPControlledSessionContext
            private let waitBegan = StartupTestCompletionFlag()
            private let outcome = WaitOutcome()
            private var waitTask: Task<Void, Never>?

            var viewModel: AgentModeViewModel {
                context.window.agentModeViewModel
            }

            private init(context: AgentRunMCPControlledSessionContext) {
                self.context = context
            }

            static func make() async throws -> StoreBackedWaiter {
                let context = try await AgentRunMCPControlledSessionContext.make(
                    workspaceNamePrefix: "Startup Snapshot",
                    workspaceSwitchReason: "agentRunStartupSnapshotTests",
                    clientName: "agent-run-startup-snapshot-tests",
                    unusedStartRunMessage: "startRun should not be used by startup snapshot tests",
                    bindWorkspaceComposeTab: true
                )
                context.session.selectedAgent = .codexExec
                return StoreBackedWaiter(context: context)
            }

            func beginWaiting(file: StaticString = #filePath, line: UInt = #line) async throws {
                var service = context.service
                let waitBegan = waitBegan
                service.beginAgentRunWait = { _, _, _ in
                    await MainActor.run { waitBegan.value = true }
                    return nil
                }
                let sessionID = context.sessionID
                let outcome = outcome
                waitTask = Task { @MainActor in
                    do {
                        outcome.value = try await service.execute(args: [
                            "op": .string("wait"),
                            "session_id": .string(sessionID.uuidString),
                            "timeout": .double(30)
                        ]).objectValue
                    } catch {
                        outcome.error = error
                    }
                    outcome.finished = true
                }
                guard await startupTestWaitBounded(until: { waitBegan.value }) else {
                    XCTFail(
                        "the wait never began: \(String(describing: outcome.error)) \(String(describing: outcome.value))",
                        file: file,
                        line: line
                    )
                    throw CancellationError()
                }
            }

            /// Submits as the MCP start's dispatch while the agent is available, then withdraws
            /// availability so the accepted start is rejected at the run gate, before any runner
            /// exists.
            func submitRejectedAtTheRunGate(_ text: String) throws {
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                XCTAssertEqual(
                    startupTestSubmitAsMCPDispatch(text, viewModel: viewModel, session: context.session),
                    .submitted
                )
                XCTAssertNotNil(context.session.unresolvedStartupTicket)
                viewModel.test_agentAvailabilityForRunOverride = { _ in false }
            }

            func result(file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Value]? {
                let outcome = outcome
                guard await startupTestWaitBounded(until: { outcome.finished }) else {
                    XCTFail("the waiting caller was never woken", file: file, line: line)
                    return nil
                }
                if let error = outcome.error {
                    throw error
                }
                return outcome.value
            }

            func storedSnapshot() async throws -> AgentRunMCPSnapshot? {
                let registration = try XCTUnwrap(viewModel.mcpRegistration(sessionID: context.sessionID))
                return await AgentRunSessionStore.snapshot(for: registration)
            }

            func tearDown() async {
                waitTask?.cancel()
                if let waitTask {
                    await startupTestAwaitBounded("the waiting caller did not finish during teardown") {
                        await waitTask.value
                    }
                }
                let viewModel = viewModel
                let tabID = context.session.tabID
                if context.session.runState.isActive || context.session.unresolvedStartupTicket != nil {
                    await startupTestAwaitBounded("the rejected start did not cancel during teardown") {
                        await viewModel.cancelAgentRun(tabID: tabID)
                    }
                }
                let context = context
                await startupTestAwaitBounded("the window did not tear down") { await context.cleanup() }
            }
        }

        @MainActor
        private final class WaitOutcome {
            var value: [String: Value]?
            var error: Error?
            var finished = false
        }

        // MARK: - Fixture

        /// Adds held `/compact` requests to the shared fixture.
        @MainActor
        private final class Fixture: StartupTestSessionFixture {
            /// Starts `/compact` on a completed MCP-controlled session with the request held and
            /// set to fail with `error` once released.
            func beginHeldFailingCompaction(
                error: Error = NSError(
                    domain: "AgentRunStartupSnapshotTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "compaction request failed"]
                )
            ) async throws -> AgentRunSessionStore.Registration {
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                controller.compactHold = hold
                controller.compactError = error
                startupTestInstallRestoredState(
                    on: session,
                    items: [.user("task", sequenceIndex: 0), .assistant("done", sequenceIndex: 1)],
                    persistedRunState: .completed
                )
                session.codexConversationID = "startup-ticket-test"
                let registration = try await activateMCPControl(startPending: false)
                XCTAssertEqual(viewModel.submitUserTurn(text: "/compact", tabID: tabID), .submittedControlPlaneCommand)
                guard await startupTestWaitBounded(until: { hold.isWaiting }) else {
                    XCTFail("the compaction request never started")
                    throw CancellationError()
                }
                XCTAssertEqual(session.runState, .running)
                return registration
            }

            /// Releases the held compaction request and waits for the row that reports it.
            func releaseCompactionFailure(
                reporting report: String = "Codex context compaction failed: compaction request failed"
            ) async throws {
                controller.compactHold?.release()
                let session = session
                guard await startupTestWaitBounded(until: { session.items.contains { $0.text == report } }) else {
                    XCTFail("\(report) was never reported: \(session.items.map(\.text))")
                    throw CancellationError()
                }
            }
        }

        private func makeFixture(
            gatedReadinessCalls: Set<Int> = [],
            selectedAgent: AgentProviderKind = .codexExec,
            claudeController: StartupTestClaudeController? = nil,
            replacementController: StartupTestCodexController? = nil,
            workspaceFileContextStore: WorkspaceFileContextStore? = nil,
            codexStallWatchdogPollIntervalNanos: UInt64? = nil,
            codexStallWatchdogProbeThreshold: TimeInterval? = nil,
            codexStallWatchdogRecoveryThreshold: TimeInterval? = nil
        ) -> Fixture {
            let readiness = StartupTestGatedReadiness(gatedCalls: gatedReadinessCalls)
            let controller = StartupTestCodexController(gatesStartup: false)
            let viewModel = AgentModeViewModel(
                testWorkspacePath: storageRoot.path,
                testWorkspaceDirectory: storageRoot,
                codexControllerFactory: { _, _, _, _, _, _ in
                    MainActor.assumeIsolated {
                        controller.startOrResumeCount == 0 ? controller : replacementController ?? controller
                    }
                },
                claudeControllerFactory: claudeController.map { claude in
                    { _, _, _, _ in claude }
                },
                mcpServerReadinessRequirement: { try await readiness.require() },
                testWorkspaceFileContextStore: workspaceFileContextStore,
                testCodexStallWatchdogPollIntervalNanos: codexStallWatchdogPollIntervalNanos,
                testCodexStallWatchdogProbeThreshold: codexStallWatchdogProbeThreshold,
                testCodexStallWatchdogRecoveryThreshold: codexStallWatchdogRecoveryThreshold
            )
            let session = startupTestCodexSession()
            session.selectedAgent = selectedAgent
            if selectedAgent != .codexExec {
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
            }
            let fixture = Fixture(
                viewModel: viewModel,
                session: session,
                readiness: readiness,
                controller: controller
            )
            addTeardownBlock { @MainActor in await fixture.tearDown() }
            return fixture
        }

        private func settleWithin(
            on fixture: StartupTestSessionFixture,
            file: StaticString = #filePath,
            line: UInt = #line,
            _ operation: @escaping @MainActor () async -> Void
        ) async throws {
            try await startupTestSettle(on: fixture, file: file, line: line, operation)
        }

        private func eventually(
            seconds: TimeInterval = 5,
            file: StaticString = #filePath,
            line: UInt = #line,
            _ condition: @MainActor () async -> Bool
        ) async throws {
            struct ConditionTimeout: Error {}
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if await condition() {
                    return
                }
                await Task.yield()
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            if await condition() {
                return
            }
            XCTFail("Timed out waiting for condition", file: file, line: line)
            throw ConditionTimeout()
        }
    }

    /// Records Claude native start/send and completes the turn when the test asks.
    /// Events are unbounded so a completion yielded before the runner subscribes is not dropped;
    /// the coordinator sends first and only then asks for the stream.
    private actor StartupTestClaudeController: NativeAgentRuntimeControlling {
        private let eventsStream: AsyncStream<NativeAgentRuntimeEvent>
        private let eventsContinuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
        private var recordedSentTexts: [String] = []
        private var sessionIsActive = false
        private var turnInFlight = false
        private let turnID = UUID()

        init() {
            let events = AsyncStream.makeStream(of: NativeAgentRuntimeEvent.self, bufferingPolicy: .unbounded)
            eventsStream = events.stream
            eventsContinuation = events.continuation
        }

        var hasActiveSession: Bool {
            sessionIsActive
        }

        var hasTurnInFlight: Bool {
            turnInFlight
        }

        var steeringSupport: NativeAgentRuntimeSteeringSupport {
            .interruptOnly
        }

        var events: AsyncStream<NativeAgentRuntimeEvent> {
            eventsStream
        }

        func sentTexts() -> [String] {
            recordedSentTexts
        }

        func sentTextCount() -> Int {
            recordedSentTexts.count
        }

        func ensureEventsStreamReady() {}
        func resetEventsStreamForNewRun() {}

        func startOrResume(
            existingSessionID: String?,
            model: String?,
            effortLevel: NativeAgentRuntimeEffortLevel?,
            systemPromptOverride: String?
        ) async throws -> NativeAgentRuntimeSessionRef {
            sessionIsActive = true
            return NativeAgentRuntimeSessionRef(sessionID: existingSessionID ?? "startup-test-claude")
        }

        func currentSessionRef() -> NativeAgentRuntimeSessionRef {
            NativeAgentRuntimeSessionRef(sessionID: "startup-test-claude")
        }

        func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) async throws {}

        func sendUserMessage(_ text: String, delivery: NativeAgentRuntimeMessageDelivery) async throws -> UUID {
            if delivery == .duringReply {
                throw NativeAgentRuntimeControllerError.steeringDuringReplyUnsupported
            }
            recordedSentTexts.append(text)
            turnInFlight = true
            return turnID
        }

        func finishTurn() {
            turnInFlight = false
            eventsContinuation.yield(.turnCompleted(turnID: turnID, status: .completed))
        }

        func interruptTurn(reason: String) -> NativeAgentRuntimeInterruptOutcome {
            .noTurnInFlight
        }

        func shutdown() {
            eventsContinuation.finish()
        }

        func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) {}

        func idleProbe() -> NativeAgentRuntimeIdleProbe {
            NativeAgentRuntimeIdleProbe(turnInFlight: turnInFlight, hasLiveBackgroundTasks: false)
        }
    }
#endif
