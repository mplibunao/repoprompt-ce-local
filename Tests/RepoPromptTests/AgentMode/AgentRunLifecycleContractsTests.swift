import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class AgentRunLifecycleContractsTests: XCTestCase {
    func testOwnershipCapturesImmutableTurnEpoch() {
        let sessionID = UUID()
        let epoch = AgentRunTurnEpoch(
            sessionID: sessionID,
            activationID: UUID(),
            registrationGeneration: 7,
            id: UUID(),
            ordinal: 3,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: sessionID,
            turnEpoch: epoch
        )
        XCTAssertEqual(ownership.turnEpoch, epoch)
        XCTAssertEqual(tracker.activeOwnership?.turnEpoch, epoch)
    }

    func testHeartbeatAdvancesSignalTimeWithoutManufacturingRealProgress() {
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: nil,
            timestampUptimeNanoseconds: 100
        )

        guard case let .accepted(providerSnapshot) = tracker.record(
            ownership: ownership,
            kind: .providerEvent,
            stage: .running,
            timestampUptimeNanoseconds: 200
        ) else {
            return XCTFail("Expected provider progress")
        }
        guard case let .accepted(heartbeatSnapshot) = tracker.record(
            ownership: ownership,
            kind: .heartbeat,
            stage: .running,
            timestampUptimeNanoseconds: 300
        ) else {
            return XCTFail("Expected heartbeat")
        }

        XCTAssertEqual(providerSnapshot.lastRealProgressUptimeNanoseconds, 200)
        XCTAssertEqual(heartbeatSnapshot.lastSignalUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastHeartbeatUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastRealProgressUptimeNanoseconds, 200)
    }

    @MainActor
    func testSessionLivenessDoesNotCreateTranscriptOrContextBuilderLogRows() {
        let agentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let agentOwnership = agentSession.beginRunAttempt(source: "test")
        agentSession.recordRunProgress(
            ownership: agentOwnership,
            kind: .heartbeat,
            stage: .running
        )
        XCTAssertTrue(agentSession.items.isEmpty)

        let contextBuilderSession = ContextBuilderAgentViewModel.TabSession(tabID: UUID())
        let contextOwnership = contextBuilderSession.beginRunAttempt(source: "test")
        contextBuilderSession.recordRunProgress(
            ownership: contextOwnership,
            kind: .providerEvent,
            stage: .running
        )
        let replacementOwnership = contextBuilderSession.beginRunAttempt(source: "test.replacement")
        XCTAssertFalse(contextBuilderSession.endRunAttempt(ifCurrent: contextOwnership, source: "test.staleCleanup"))
        XCTAssertEqual(contextBuilderSession.activeRunOwnership, replacementOwnership)
        XCTAssertTrue(contextBuilderSession.endRunAttempt(ifCurrent: replacementOwnership, source: "test.cleanup"))
        XCTAssertNil(contextBuilderSession.activeRunOwnership)
        XCTAssertTrue(contextBuilderSession.agentLog.isEmpty)
    }

    @MainActor
    func testTerminalCommitRejectsStaleDrainAndDoesNotRepublishResolvedRevision() async throws {
        let host = TerminalCommitHost()
        let drainGeneration = host.providerDrainGeneration

        let staleRevision = await host.commit(.completed, drainGeneration: drainGeneration - 1)
        XCTAssertNil(staleRevision)
        XCTAssertEqual(host.publicationCount, 0)
        XCTAssertNil(host.lifecycle.lastTerminalCommitRevision)
        XCTAssertEqual(host.rows, ["sent", "queued"], "a rejected commit took the queue from the run that goes on")

        let firstCandidate = await host.commit(.completed, drainGeneration: drainGeneration)
        let firstRevision = try XCTUnwrap(firstCandidate)
        XCTAssertEqual(host.publicationCount, 1)
        XCTAssertEqual(host.lifecycle.lastTerminalPublicationResult, .accepted(successorEpoch: nil))

        let repeatedCandidate = await host.commit(.completed, drainGeneration: drainGeneration)
        let repeatedRevision = try XCTUnwrap(repeatedCandidate)
        XCTAssertEqual(repeatedRevision, firstRevision)
        XCTAssertEqual(host.publicationCount, 1)
    }

    /// A run that ends without starting its follow-up gives the queue back before its end is recorded,
    /// so the end belongs to the last message that was sent.
    @MainActor
    func testTerminalCommitReturnsTheQueueBeforeItChoosesTheRunsLastRow() async {
        let endings: [(state: AgentSessionRunState, supportsFollowUp: Bool)] = [
            (.failed, true),
            (.cancelled, true),
            (.completed, false)
        ]
        for ending in endings {
            let host = TerminalCommitHost()
            _ = await host.commit(ending.state, supportsFollowUp: ending.supportsFollowUp)
            XCTAssertEqual(host.rowsAtRecordedEnds, ["sent"], "\(ending)")
        }

        let host = TerminalCommitHost()
        _ = await host.commit(.completed, supportsFollowUp: true)
        XCTAssertEqual(host.publicationCount, 1)
        XCTAssertEqual(host.rows, ["sent", "queued"], "the follow-up this run starts went back to the user")
    }
}

/// The state a terminal commit works on: one run, the row of its last sent message, and the row of a
/// message queued behind it, which goes when the queue is returned.
@MainActor
private final class TerminalCommitHost {
    let lifecycle = AgentRunAttemptLifecycle()
    let providerDrainGeneration: UInt64 = 7
    private(set) var rows = ["sent", "queued"]
    private(set) var publicationCount = 0
    /// The row each recorded end belongs to.
    private(set) var rowsAtRecordedEnds: [String] = []

    private let tabID = UUID()
    private let runID = UUID()
    private let rowIDs = ["sent": UUID(), "queued": UUID()]
    private let barrier = AgentRunTerminalCommitBarrier()
    private let ownership: AgentRunOwnership

    init() {
        ownership = lifecycle.beginAttempt(context: .init(tabID: tabID, persistentSessionID: nil))
    }

    func commit(
        _ state: AgentSessionRunState,
        supportsFollowUp: Bool = false,
        drainGeneration: UInt64? = nil
    ) async -> AgentRunTerminalCommitRevision? {
        await barrier.commit(.init(
            binding: binding,
            ownership: ownership,
            expectedRunID: runID,
            terminalState: state,
            source: "test.terminalCommit",
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: false,
            supportsFollowUp: supportsFollowUp,
            notifyTurnComplete: false,
            providerDrainGeneration: drainGeneration ?? providerDrainGeneration
        ))
    }

    private var binding: AgentRunTerminalSessionBinding {
        AgentRunTerminalSessionBinding(
            tabID: tabID,
            lifecycle: lifecycle,
            hooks: .init(
                flushPendingAssistantDelta: {},
                finalizeStreamingItems: {},
                finalizePendingToolCalls: { _ in },
                finalizeNonCodexTurnUsage: {},
                cancelPendingInteractions: { _ in },
                finalizeAttachments: { _, _ in },
                setAgentRunInactive: {},
                prepareTerminalPublication: {},
                makeTerminalPublicationEnvelope: { _, _, _, _ in nil },
                updateBindings: {},
                notifyAgentTurnComplete: {},
                scheduleSave: {},
                publishTerminalCommit: { [self] _, _ in
                    publicationCount += 1
                    return .accepted(successorEpoch: nil)
                },
                admitQueuedFollowUp: { nil },
                startFollowUpRun: { _, _ in },
                returnQueuedMessages: { [self] in rows = ["sent"] },
                returnMessageOfFailedStart: { _, _ in false }
            ),
            validatesOwnership: { [self] candidate, _ in candidate == lifecycle.activeOwnership },
            providerDrainGeneration: { [self] in providerDrainGeneration },
            terminalTurnID: { [self] in rows.last.flatMap { rowIDs[$0] } },
            queuedFollowUp: { nil },
            setFollowUpPending: { _ in },
            removeFirstQueuedFollowUp: { nil },
            appendError: { _ in },
            finishActiveState: { [self] candidate, _, _ in
                _ = lifecycle.endAttempt(ifCurrent: candidate)
            },
            retainProcessRunIdentity: { [self] _, rowID in
                rowsAtRecordedEnds += rowIDs.filter { $0.value == rowID }.map(\.key)
            },
            sourceItemsRevision: { 3 },
            assistantDeltaFlushGeneration: { 5 },
            latestFailureText: { nil }
        )
    }
}
