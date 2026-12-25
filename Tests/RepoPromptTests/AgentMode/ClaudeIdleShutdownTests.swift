import Foundation
@testable import RepoPromptApp
import XCTest

#if DEBUG
    /// Drives Claude idle provider shutdown through the real submission, runner, terminal barrier,
    /// and coordinator. The provider process is a recording fake. The idle timer runs on a manual
    /// clock: a deadline passes only when a test advances it.
    @MainActor
    final class ClaudeIdleShutdownTests: XCTestCase {
        private typealias Outcome = ClaudeAgentModeCoordinator.IdleTimerOutcome

        /// The default setting of 5 minutes, which every fixture starts with.
        private static let interval: Duration = .seconds(GlobalSettingsStore.defaultIdleProviderShutdownMinutes * 60)

        private var storageRoot: URL!

        override func setUp() async throws {
            try await super.setUp()
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClaudeIdleShutdownTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            if let storageRoot {
                try? FileManager.default.removeItem(at: storageRoot)
            }
            storageRoot = nil
            try await super.tearDown()
        }

        func testIdleRetirementResumesWithFreshProcessRunIdentity() async throws {
            let fixture = makeFixture()
            let session = fixture.session
            let clock = fixture.idle.clock

            // The process is attached when the first message is sent, and its run ends 3 minutes later.
            try await fixture.sendTurn("first message")
            clock.advance(by: .seconds(3 * 60))
            try await fixture.completeSentTurn()
            let terminalDeadline = clock.now + Self.interval
            let firstRunID = try XCTUnwrap(session.runID)
            let providerSessionID = try XCTUnwrap(session.providerSessionID)
            let itemsBefore = session.items
            let revisionBefore = session.lastTerminalCommitRevision
            let publicationBefore = session.lastTerminalPublicationResult

            // The deadline armed at attach passes, but the terminal restarted the timer.
            clock.advance(by: .seconds(2 * 60))
            try await expectIdleOutcomes([.stale], on: fixture, countingStale: true)
            XCTAssertEqual(clock.pendingDeadlines, [terminalDeadline])
            XCTAssertEqual(fixture.claude.shutdownsStarted, 0)

            clock.advance(by: .seconds(3 * 60 - 1))
            XCTAssertEqual(clock.pendingDeadlines, [terminalDeadline], "a deadline before the terminal's came due")
            XCTAssertEqual(fixture.claude.shutdownsStarted, 0)

            clock.advance(by: .seconds(1))
            try await expectIdleOutcomes([.stale, .retired], on: fixture, countingStale: true)
            try await startupTestEventually {
                fixture.claude.shutdownObservations.count == 1
                    && !fixture.coordinator.hasPendingResumeTransfer(for: session)
            }
            XCTAssertNil(session.claudeController)
            XCTAssertNil(session.runID, "the retired process kept its run ID")
            XCTAssertEqual(session.providerSessionID, providerSessionID)
            XCTAssertEqual(session.items, itemsBefore)
            XCTAssertEqual(session.runState, .completed)
            XCTAssertEqual(session.lastTerminalCommitRevision, revisionBefore)
            XCTAssertEqual(session.lastTerminalPublicationResult, publicationBefore)

            try await fixture.sendTurn("second message")
            let secondRunID = try XCTUnwrap(session.runID)
            XCTAssertNotEqual(secondRunID, firstRunID)
            XCTAssertEqual(fixture.claude.runtimeRunIDs, [firstRunID, secondRunID])
            XCTAssertEqual(fixture.claude.sessionStartTargets, [nil, providerSessionID])
        }

        /// A running process keeps the effort it was last sent, so each turn on it first reconciles
        /// the model and effort. A reconcile that fails doesn't hold the turn back.
        func testEachTurnReconcilesModelAndEffortBeforeItsMessage() async throws {
            let fixture = makeFixture()
            fixture.claude.failingReconciles = [.processNotRunning]

            try await fixture.runTurn("first message")
            try await fixture.runTurn("second message")

            XCTAssertEqual(fixture.claude.runtimesCreated, 1, "Both turns ran on one process")
            XCTAssertEqual(fixture.claude.sentMessages.count, 2)
            XCTAssertEqual(fixture.claude.reconcileSentMessageCounts, [0, 1])
        }

        /// A model list that arrives while the step before a message waits for its reply changes the
        /// effort the composer shows, so the step runs again before the message.
        func testListArrivingDuringTheStepReachesTheProcessBeforeTheMessage() async throws {
            let store = try makeModelStore()
            func report(_ effort: String) {
                store.accept(modelsJSON: Self.opus91Report(effort), reportedAt: .now)
            }
            report("high")
            try await ClaudeDiscoveredModelStore.$current.withValue(store) {
                let fixture = makeFixture()
                fixture.session.selectedModelRaw = "claude-opus-9-1"
                // Sends `text` while the step's reply is held, and reports `lists` during the wait.
                @MainActor
                func sendTurn(_ text: String, reportingDuringTheStep lists: [String]) async throws {
                    let reply = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(reply)
                    fixture.claude.nextReconcileHold = reply
                    let turn = Task { try await fixture.sendTurn(text) }
                    try await startupTestEventually { reply.isWaiting }
                    lists.forEach(report)
                    reply.release()
                    try await turn.value
                }

                try await fixture.runTurn("first message")
                report("medium")
                try await sendTurn("second message", reportingDuringTheStep: ["low"])
                try await fixture.completeSentTurn()
                // A list that changes and changes back during the wait still counts as a change.
                try await sendTurn("third message", reportingDuringTheStep: ["medium", "low"])

                XCTAssertEqual(fixture.claude.reconciledEfforts, [.high, .medium, .low, .low, .low])
                XCTAssertEqual(fixture.claude.reconcileSentMessageCounts, [0, 1, 1, 2, 2], "Both steps precede their message")
                XCTAssertEqual(fixture.claude.sentMessages.count, 3)
            }
        }

        /// The step before a message runs at most twice. A list that arrives during both leaves the
        /// process on an effort the newest list doesn't have, so the message isn't sent.
        func testMessageIsNotSentWhenTheSecondStepIsAlsoOutOfDate() async throws {
            let store = try makeModelStore()
            store.accept(modelsJSON: Self.opus91Report("high"), reportedAt: .now)
            try await ClaudeDiscoveredModelStore.$current.withValue(store) {
                let fixture = makeFixture()
                fixture.session.selectedModelRaw = "claude-opus-9-1"
                // Holds both replies of the step that `send` causes, and reports one list during each.
                @MainActor
                func reporting(_ first: String, _ second: String, during send: @escaping @MainActor () async throws -> Void) async throws {
                    let replies = [StartupTestHeldGate(), StartupTestHeldGate()]
                    fixture.cleanup.heldGates.append(contentsOf: replies)
                    fixture.claude.nextReconcileHold = replies[0]
                    let turn = Task { try await send() }
                    for (reply, list) in zip(replies, [first, second]) {
                        try await startupTestEventually { reply.isWaiting }
                        if reply === replies[0] {
                            fixture.claude.nextReconcileHold = replies[1]
                        }
                        store.accept(modelsJSON: list, reportedAt: .now)
                        reply.release()
                    }
                    try await turn.value
                }

                try await fixture.runTurn("first message")
                // The second list only adds another model, so this session's effort is current.
                try await reporting(Self.opus91Report("medium"), Self.opus91Report("medium", addingAnotherModel: true)) {
                    try await fixture.sendTurn("second message")
                }
                try await fixture.completeSentTurn()
                XCTAssertEqual(fixture.claude.sentMessages.count, 2)

                try await reporting(Self.opus91Report("high"), Self.opus91Report("low")) {
                    try await fixture.submitAndAwaitFailure("third message")
                }
                XCTAssertEqual(fixture.claude.sentMessages.count, 2)
                XCTAssertEqual(fixture.errorTexts, [
                    "Claude native send failed because the model or effort changed repeatedly before dispatch."
                ])
                XCTAssertEqual(fixture.claude.reconciledEfforts, [.high, .high, .medium, .medium, .high])
            }
        }

        private func makeModelStore() throws -> ClaudeDiscoveredModelStore {
            let suiteName = "ClaudeIdleShutdownTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
            return ClaudeDiscoveredModelStore(defaults: defaults)
        }

        /// A list that gives Opus 9.1 one effort, so a preference stored on this machine can't change it.
        private static func opus91Report(_ effort: String, addingAnotherModel: Bool = false) -> String {
            let another = addingAnotherModel ? #", {"value": "claude-fable-9-2", "supportedEffortLevels": ["high"]}"# : ""
            return #"[{"value": "claude-opus-9-1", "supportedEffortLevels": ["\#(effort)"]}\#(another)]"#
        }

        func testBusySessionKeepsProcessUntilWorkClears() async throws {
            let protections: [Protection] = [
                Protection("pending interaction") { fixture in
                    fixture.session.pendingApproval = startupTestClaudeApprovalRequest(id: "approval")
                    return { fixture.session.pendingApproval = nil }
                },
                Protection("pending instruction") { fixture in
                    fixture.session.pendingInstructions = [AgentQueuedInstruction(
                        text: "queued",
                        submissionID: nil,
                        constituentSubmissionIDs: [],
                        restorationDraftText: "queued"
                    )]
                    return { fixture.session.pendingInstructions = [] }
                },
                Protection("follow-up pending") { fixture in
                    fixture.session.mcpFollowUpRunPending = true
                    return { fixture.session.mcpFollowUpRunPending = false }
                },
                Protection("unresolved startup ticket") { fixture in
                    let ticket = try XCTUnwrap(fixture.session.installStartupTicketIfAbsent())
                    return { ticket.resolve(.cancelled) }
                },
                Protection("MCP pending start") { fixture in
                    fixture.session.mcpPendingStartOwner = UUID()
                    return { fixture.session.mcpPendingStartOwner = nil }
                },
                Protection("composer submission in flight") { fixture in
                    fixture.session.activeComposerSubmitAttempt = Self.composerSubmitAttempt(for: fixture.session)
                    return { fixture.session.activeComposerSubmitAttempt = nil }
                },
                Protection("MCP epoch preparation") { fixture in
                    fixture.session.mcpEpochPreparation = Task {}
                    return { fixture.session.mcpEpochPreparation = nil }
                },
                Protection("pending superseding completion") { fixture in
                    fixture.session.pendingSupersedingTurnCompletions = 1
                    return { fixture.session.pendingSupersedingTurnCompletions = 0 }
                },
                Protection("queued ACP steering") { fixture in
                    fixture.session.pendingACPSteeringInstructions = [Self.acpSteeringInstruction(for: fixture.session)]
                    return { fixture.session.pendingACPSteeringInstructions = [] }
                },
                Protection("initial worktree preparation") { fixture in
                    fixture.session.isPreparingInitialWorktree = true
                    return { fixture.session.isPreparingInitialWorktree = false }
                },
                Protection("binding transition") { fixture in
                    let generation = fixture.session.beginPersistentBindingTransition()
                    return { fixture.session.finishPersistentBindingTransition(generation: generation) }
                },
                Protection("MCP tool on the run ID") { fixture in
                    let runID = try XCTUnwrap(fixture.session.runID)
                    fixture.idle.runIDsWithActiveMCPTools.insert(runID)
                    return { fixture.idle.runIDsWithActiveMCPTools.remove(runID) }
                },
                Protection("child wait on the run ID") { fixture in
                    let runID = try XCTUnwrap(fixture.session.runID)
                    fixture.idle.runIDsWithActiveChildWaits.insert(runID)
                    return { fixture.idle.runIDsWithActiveChildWaits.remove(runID) }
                },
                Protection("turn in flight") { fixture in
                    fixture.claude.probeReportsTurnInFlight = true
                    return { fixture.claude.probeReportsTurnInFlight = false }
                },
                Protection("missing provider ID") { fixture in
                    let providerSessionID = fixture.session.providerSessionID
                    fixture.session.providerSessionID = nil
                    return { fixture.session.providerSessionID = providerSessionID }
                }
            ]
            for protection in protections {
                try await expectProtectionKeepsProcess(protection)
            }

            // A message admitted while the probe is out keeps the process, and its run uses it.
            try await withFixture("submission admitted during the probe") { fixture in
                try await fixture.runTurn("turn")
                let probeHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(probeHold)
                fixture.claude.probeHold = probeHold
                fixture.idle.clock.advance(by: Self.interval)
                try await startupTestEventually { probeHold.isWaiting }
                let startupDeadline = ContinuousClock.now + .seconds(30)
                let ticket = try fixture.submit("admitted during the probe")
                probeHold.release()
                try await expectIdleOutcomes([.rearmed], on: fixture, "submission admitted during the probe")
                XCTAssertEqual(fixture.claude.shutdownsStarted, 0)

                try await fixture.awaitSentTurn(ticket, sentBefore: 1, deadline: startupDeadline)
                XCTAssertEqual(fixture.claude.runtimesCreated, 1, "the admitted message started a new process")
                try await fixture.completeSentTurn()
                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.rearmed, .retired], on: fixture, "submission admitted during the probe")
            }

            // Another session waiting on this one reads its run state, not its process.
            try await withFixture("outside waiter") { fixture in
                try await fixture.runTurn("turn")
                fixture.idle.runIDsWithActiveChildWaits.insert(UUID())
                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.retired], on: fixture, "outside waiter")
            }
        }

        /// A live background task keeps the process until 120 minutes after the terminal that
        /// armed the timer, and no longer. At a 7-minute setting the last re-arm is cut short to
        /// end at that cap, not a full interval past it.
        func testLiveBackgroundTaskKeepsProcessOnlyUntilCap() async throws {
            let label = "live background task"
            let fixture = makeFixture()
            let clock = fixture.idle.clock
            fixture.idle.idleMinutes = 7
            try await fixture.runTurn("turn")
            let capDeadline = clock.now + .seconds(120 * 60)
            fixture.claude.probeReportsLiveBackgroundTasks = true

            // The deadlines at 7, 14, …, 119 minutes each keep the process.
            for deadlines in 1 ... 17 {
                clock.advance(by: .seconds(7 * 60))
                try await expectIdleOutcomes(Array(repeating: .rearmed, count: deadlines), on: fixture, label)
            }
            XCTAssertEqual(fixture.claude.shutdownsStarted, 0, label)
            try await startupTestEventually { !clock.pendingDeadlines.isEmpty }
            XCTAssertEqual(clock.pendingDeadlines, [capDeadline], label)

            clock.advance(by: .seconds(60))
            try await expectIdleOutcomes(Array(repeating: .rearmed, count: 17) + [.retired], on: fixture, label)
            try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
        }

        /// A turn Claude Code starts while the deadline's probe is out keeps the process, though
        /// the probe saw no work: the recheck after the probe sees the provider turn waiting for
        /// adoption. The process stays while the adopted run works and retires a full interval after
        /// that run publishes.
        func testProviderTurnStartedDuringTheProbeKeepsTheProcessUntilItsRunPublishes() async throws {
            let fixture = makeFixture()
            try await fixture.runTurn("turn")
            let runtime = try XCTUnwrap(fixture.claude.runtimes.last)
            let probeHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(probeHold)
            fixture.claude.probeHold = probeHold
            fixture.idle.clock.advance(by: Self.interval)
            try await startupTestEventually { probeHold.isWaiting }

            let wakeUp = UUID()
            await runtime.emit(.providerTurnStarted(turnID: wakeUp))
            try await startupTestEventually { fixture.coordinator.hasPendingProviderWork(for: fixture.session) }
            probeHold.release()
            try await expectIdleOutcomes([.rearmed], on: fixture, "provider turn during the probe")
            try await startupTestEventually { fixture.session.runState == .running }
            XCTAssertNotNil(fixture.session.activeRunOwnership)

            fixture.idle.clock.advance(by: Self.interval)
            try await expectIdleOutcomes([.rearmed, .rearmed], on: fixture, "adopted run working")
            XCTAssertEqual(fixture.claude.shutdownsStarted, 0)

            await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
            try await startupTestEventually(seconds: 15) {
                fixture.session.runState == .completed && !fixture.session.terminalCommitInProgress
            }
            fixture.idle.clock.advance(by: Self.interval)
            try await expectIdleOutcomes([.rearmed, .rearmed, .retired], on: fixture, "after publication")
            XCTAssertEqual(fixture.claude.runtimesCreated, 1)
        }

        func testTimerEndsWithoutShutdownWhenControllerReplacedOrSettingOff() async throws {
            do {
                let fixture = makeFixture()
                try await fixture.runTurn("turn")
                let replacement = fixture.claude.makeRuntime(runID: UUID())
                fixture.session.claudeController = replacement
                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.ended], on: fixture, "controller replaced")
                XCTAssertEqual(fixture.claude.shutdownsStarted, 0)
                XCTAssertTrue(fixture.session.claudeController === replacement)
            }
            do {
                let fixture = makeFixture()
                try await fixture.runTurn("turn")
                fixture.idle.idleMinutes = 0
                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.ended], on: fixture, "setting 0 at the deadline")
                XCTAssertEqual(fixture.claude.shutdownsStarted, 0)
                XCTAssertNotNil(fixture.session.claudeController)
            }
        }

        func testMessageDuringRetirementWaitsForOldProcess() async throws {
            // A conversation reset can move the retirement's transfer to the retired list before
            // the retirement's own wait on that transfer starts.
            for resetsBeforeTheWaitStarts in [false, true] {
                let label = resetsBeforeTheWaitStarts ? "reset before the wait starts" : "no reset"
                let fixture = makeFixture()
                try await fixture.runTurn("first message")
                let providerSessionID = try XCTUnwrap(fixture.session.providerSessionID)
                let shutdownHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(shutdownHold)
                fixture.claude.shutdownHold = shutdownHold
                if resetsBeforeTheWaitStarts {
                    // `.retired` is reported in the retirement's main-actor slice, before its wait
                    // task can run.
                    fixture.onIdleOutcome = { [weak fixture] outcome in
                        guard outcome == .retired, let fixture else { return }
                        fixture.coordinator.prepareForConversationResetSync(fixture.session)
                    }
                }

                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.retired], on: fixture, label)
                try await startupTestEventually { fixture.claude.shutdownsStarted == 1 }

                let transferWaitsBefore = fixture.runAttemptTransferWaits
                let ticket = try fixture.submit("sent while the old process exits")
                try await startupTestJoin(ticket.task)
                try await startupTestEventually { fixture.runAttemptTransferWaits == transferWaitsBefore + 1 }
                XCTAssertEqual(fixture.claude.runtimesCreated, 1, label)
                XCTAssertEqual(fixture.claude.sessionStarts, 1, label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, label)

                shutdownHold.release()
                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                XCTAssertEqual(fixture.claude.events, [
                    .created(runtime: 0),
                    .sessionStarted(runtime: 0),
                    .messageSent(runtime: 0),
                    .shutdownFinished(runtime: 0),
                    .created(runtime: 1),
                    .sessionStarted(runtime: 1),
                    .messageSent(runtime: 1)
                ], label)
                XCTAssertEqual(fixture.claude.sessionStartTargets, [nil, providerSessionID], label)
            }
        }

        func testRetirementSurvivesTimerReplacementAndStop() async throws {
            let fixture = makeFixture()
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            try await fixture.runTurn("first message")
            let providerSessionID = try XCTUnwrap(fixture.session.providerSessionID)
            let shutdownHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(shutdownHold)
            fixture.claude.shutdownHold = shutdownHold

            fixture.idle.clock.advance(by: Self.interval)
            try await expectIdleOutcomes([.retired], on: fixture)
            try await startupTestEventually { fixture.claude.shutdownsStarted == 1 }

            // While the old process exits, arm the tab's timer. With no controller attached, arming
            // cancels whatever task the tab's timer slot holds, so this step fails if the timer task
            // awaited the shutdown itself and kept its entry meanwhile. Then hide Agent Mode, and
            // send and cancel a message.
            fixture.coordinator.armClaudeIdleTimer(for: fixture.session)
            fixture.coordinator.stop()
            let transferWaitsBefore = fixture.runAttemptTransferWaits
            let cancelled = try fixture.submit("cancelled message")
            try await startupTestJoin(cancelled.task)
            try await startupTestEventually { fixture.runAttemptTransferWaits == transferWaitsBefore + 1 }
            try await startupTestSettle(on: fixture) { await viewModel.cancelAgentRun(tabID: tabID) }
            try await startupTestEventually { !fixture.session.runState.isActive && fixture.session.agentTask == nil }

            let second = try fixture.submit("second message")
            try await startupTestJoin(second.task)
            try await startupTestEventually { fixture.runAttemptTransferWaits == transferWaitsBefore + 2 }
            XCTAssertEqual(fixture.claude.runtimesCreated, 1)

            shutdownHold.release()
            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertEqual(fixture.claude.shutdownObservations, [
                .init(runtime: 0, cancelledAtStart: false, cancelledAtFinish: false)
            ])
            XCTAssertEqual(fixture.claude.runtimesCreated, 2)
            XCTAssertEqual(
                fixture.claude.events.firstIndex(of: .shutdownFinished(runtime: 0)).map { $0 + 1 },
                fixture.claude.events.firstIndex(of: .created(runtime: 1)),
                "the next process started before the old one exited"
            )
            XCTAssertTrue(fixture.claude.sentMessages[1].contains("second message"), fixture.claude.sentMessages[1])
            XCTAssertFalse(fixture.claude.sentMessages.contains { $0.contains("cancelled message") })
            XCTAssertEqual(fixture.claude.sessionStartTargets, [nil, providerSessionID])
        }

        /// A resume that fails is retried once on a new process. Only when the retry fails too does
        /// the session start a new conversation from RepoPrompt's transcript, and say so.
        func testFailedResumeRetriesOnceThenRestartsWithNotice() async throws {
            let savedID = "saved-claude-session"
            let notice = ClaudeAgentModeCoordinator.resumeFallbackNotice

            do {
                let label = "one failed resume"
                let fixture = makeResumingFixture(providerSessionID: savedID)
                fixture.claude.failingStarts = [.processNotRunning]
                try await fixture.sendTurn("after one failure")
                XCTAssertEqual(fixture.claude.events, [
                    .created(runtime: 0),
                    .shutdownFinished(runtime: 0),
                    .created(runtime: 1),
                    .sessionStarted(runtime: 1),
                    .messageSent(runtime: 1)
                ], label)
                XCTAssertEqual(fixture.claude.sessionStartTargets, [savedID, savedID], label)
                // Replacing the failed controller leaves the run's MCP tool tracking running.
                let runID = try XCTUnwrap(fixture.session.runID, label)
                XCTAssertEqual(fixture.coordinator.test_trackedToolRunID(for: fixture.session), runID, label)
                let sent = try XCTUnwrap(fixture.claude.sentMessages.last, label)
                XCTAssertFalse(sent.contains("<forked_session"), "\(label): \(sent)")
                XCTAssertEqual(Self.systemTexts(in: fixture.session), [], label)
                XCTAssertEqual(fixture.session.providerSessionID, savedID, label)
            }

            do {
                let label = "two failed resumes"
                let fixture = makeResumingFixture(providerSessionID: savedID)
                fixture.claude.failingStarts = [.processNotRunning, .initializationFailed("no conversation found")]
                try await fixture.sendTurn("after two failures")
                XCTAssertEqual(fixture.claude.events, [
                    .created(runtime: 0),
                    .shutdownFinished(runtime: 0),
                    .created(runtime: 1),
                    .shutdownFinished(runtime: 1),
                    .created(runtime: 2),
                    .sessionStarted(runtime: 2),
                    .messageSent(runtime: 2)
                ], label)
                XCTAssertEqual(fixture.claude.sessionStartTargets, [savedID, savedID, nil], label)
                // The new conversation receives the earlier exchange ahead of the message.
                let sent = try XCTUnwrap(fixture.claude.sentMessages.last, label)
                let handoff = try XCTUnwrap(sent.range(of: "</forked_session>"), "\(label): \(sent)")
                XCTAssertTrue(sent[..<handoff.lowerBound].contains("the earlier fact is 42"), "\(label): \(sent)")
                XCTAssertTrue(sent[handoff.upperBound...].contains("after two failures"), "\(label): \(sent)")
                XCTAssertEqual(Self.systemTexts(in: fixture.session), [notice], label)
                // Nothing follows the notice when the provider has the message, so the reply
                // comes after it.
                XCTAssertEqual(fixture.session.items.last?.text, notice, label)
            }

            do {
                let label = "the new conversation fails to start too"
                let fixture = makeResumingFixture(providerSessionID: savedID)
                fixture.claude.failingStarts = [.processNotRunning, .processNotRunning, .processNotRunning]
                try await fixture.submitAndAwaitFailure("after three failures")
                XCTAssertEqual(fixture.claude.sessionStartTargets, [savedID, savedID, nil], label)
                XCTAssertEqual(fixture.claude.sentMessages, [], label)
                XCTAssertEqual(Self.systemTexts(in: fixture.session), [], label)
                XCTAssertEqual(
                    fixture.errorTexts,
                    ["Claude native start failed: \(NativeAgentRuntimeControllerError.processNotRunning.localizedDescription)"],
                    label
                )
            }

            do {
                let label = "a failure a new process cannot fix"
                let fixture = makeResumingFixture(providerSessionID: savedID)
                // Every start would fail this way, so a retry would only fail again.
                fixture.claude.failingStarts = [.liveModelSwitchRequiresRestart, .liveModelSwitchRequiresRestart]
                try await fixture.submitAndAwaitFailure("after a model switch failure")
                XCTAssertEqual(fixture.claude.sessionStartTargets, [savedID], label)
                XCTAssertEqual(Self.systemTexts(in: fixture.session), [], label)
                XCTAssertEqual(
                    fixture.errorTexts,
                    ["Claude native start failed: \(NativeAgentRuntimeControllerError.liveModelSwitchRequiresRestart.localizedDescription)"],
                    label
                )
            }
        }

        /// The session keeps its process past a deadline while `protection` holds, and retires a
        /// full interval later once it is released.
        private func expectProtectionKeepsProcess(_ protection: Protection) async throws {
            let label = protection.label
            try await withFixture(label) { fixture in
                try await fixture.runTurn("turn")
                let controller = try XCTUnwrap(fixture.session.claudeController, label)
                var release: (@MainActor () -> Void)? = try protection.apply(fixture)
                fixture.cleanup.releases.append {
                    release?()
                    release = nil
                }

                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.rearmed], on: fixture, label)
                XCTAssertEqual(fixture.claude.shutdownsStarted, 0, label)
                XCTAssertTrue(fixture.session.claudeController === controller, label)

                release?()
                release = nil
                fixture.idle.clock.advance(by: Self.interval)
                try await expectIdleOutcomes([.rearmed, .retired], on: fixture, label)
                try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
            }
        }

        private func withFixture(
            _ label: String,
            _ operation: @MainActor (Fixture) async throws -> Void
        ) async throws {
            let fixture = makeFixture()
            do {
                try await operation(fixture)
            } catch {
                await fixture.tearDown()
                throw FixtureFailure(details: "\(label): \(error); teardownSucceeded=\(fixture.tearDownSucceeded)")
            }
            await fixture.tearDown()
            guard fixture.tearDownSucceeded else {
                throw FixtureFailure(details: "\(label): fixture teardown did not finish")
            }
        }

        private struct FixtureFailure: Error, CustomStringConvertible {
            let details: String
            var description: String {
                details
            }
        }

        // MARK: - Fixture

        /// Work that keeps an idle session's process. `apply` installs it and returns its release.
        private struct Protection {
            let label: String
            let apply: @MainActor (Fixture) throws -> @MainActor () -> Void

            init(_ label: String, apply: @escaping @MainActor (Fixture) throws -> @MainActor () -> Void) {
                self.label = label
                self.apply = apply
            }
        }

        /// A Claude session in a view model whose idle timer runs on a manual clock, recording the
        /// decisions its deadlines make and the run attempts that wait for its resume transfer.
        @MainActor
        private final class Fixture: StartupTestSessionFixture {
            let claude: StartupTestClaudeRecorder
            let idle: StartupTestIdleEnvironment
            /// What each of this tab's idle-timer deadlines decided, in order.
            private(set) var idleOutcomes: [Outcome] = []
            /// Called with each decision as the coordinator reports it, in the same main-actor slice.
            var onIdleOutcome: (@MainActor (Outcome) -> Void)?
            /// Run attempts that reached the wait for this tab's resume transfer.
            private(set) var runAttemptTransferWaits = 0
            private var didTearDown = false
            private(set) var tearDownSucceeded = false

            var coordinator: ClaudeAgentModeCoordinator {
                viewModel.claudeCoordinator
            }

            init(
                viewModel: AgentModeViewModel,
                session: AgentModeViewModel.TabSession,
                readiness: StartupTestGatedReadiness,
                controller: StartupTestCodexController,
                claude: StartupTestClaudeRecorder,
                idle: StartupTestIdleEnvironment
            ) {
                self.claude = claude
                self.idle = idle
                super.init(viewModel: viewModel, session: session, readiness: readiness, controller: controller)
                let tabID = session.tabID
                viewModel.claudeCoordinator.test_idleTimerOutcomeObserver = { [weak self] observedTabID, outcome in
                    guard observedTabID == tabID, let self else { return }
                    idleOutcomes.append(outcome)
                    onIdleOutcome?(outcome)
                }
                viewModel.claudeCoordinator.test_runAttemptWillAwaitResumeTransfer = { [weak self] waitingSession in
                    guard waitingSession.tabID == tabID else { return }
                    self?.runAttemptTransferWaits += 1
                }
            }

            override func tearDown() async {
                guard !didTearDown else { return }
                didTearDown = true
                let runTask = session.agentTask
                await super.tearDown()
                idle.clock.cancelSleepers()
                var shutdownFinished = false
                await startupTestAwaitBounded("Claude fixture shutdown did not finish", seconds: 30) {
                    await self.coordinator.shutdownClaudeSessionIfNeeded(self.session)
                    shutdownFinished = true
                }
                // The shared cleanup reports timeouts without returning a result. A case must
                // establish completion before another case can use the same storage root.
                var startsFinished = true
                for ticket in cleanup.tickets {
                    guard let task = ticket.task else { continue }
                    let finished = await startupTestJoinBounded(task, "Claude fixture startup did not finish", seconds: 30)
                    startsFinished = startsFinished && finished
                }
                let runnerFinished: Bool = if let runTask {
                    await startupTestJoinBounded(runTask, "Claude fixture runner did not finish", seconds: 30)
                } else {
                    true
                }
                tearDownSucceeded = shutdownFinished && startsFinished && runnerFinished
            }

            /// Sends `text` as a manual turn and waits until the provider has it and its run is routed.
            func sendTurn(_ text: String) async throws {
                let deadline = ContinuousClock.now + .seconds(30)
                let sentBefore = claude.sentMessages.count
                let ticket = try submit(text)
                try await awaitSentTurn(ticket, sentBefore: sentBefore, deadline: deadline)
            }

            func awaitSentTurn(
                _ ticket: AgentRunStartupTicket,
                sentBefore: Int,
                deadline: ContinuousClock.Instant
            ) async throws {
                do {
                    let task = try XCTUnwrap(ticket.task, "the submitted turn has no startup task")
                    // Runner adoption completes before provider delivery or routing acknowledgement.
                    try await startupTestJoin(task, seconds: secondsRemaining(until: deadline))
                    guard ticket.phase == .accepted else {
                        throw FixtureFailure(details: "the runner did not accept the turn")
                    }
                    let sent = try await startupTestWaitBounded(seconds: secondsRemaining(until: deadline)) {
                        self.claude.sentMessages.count == sentBefore + 1
                            || self.session.runState == .failed
                            || !self.errorTexts.isEmpty
                    }
                    guard sent, claude.sentMessages.count == sentBefore + 1 else {
                        throw FixtureFailure(details: "the provider did not receive exactly one new message")
                    }
                    let runID = try XCTUnwrap(session.runID)
                    try await startupTestSettle(on: self, seconds: secondsRemaining(until: deadline)) {
                        await MCPRoutingWaiter.notifyRouted(runID: runID)
                    }
                } catch {
                    throw FixtureFailure(details: "\(error); \(startupDiagnostics(ticket))")
                }
            }

            private func secondsRemaining(until deadline: ContinuousClock.Instant) throws -> TimeInterval {
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                guard seconds > 0 else {
                    throw FixtureFailure(details: "the 30-second startup deadline expired")
                }
                return seconds
            }

            private func startupDiagnostics(_ ticket: AgentRunStartupTicket) -> String {
                "phase=\(ticket.phase.rawValue) readinessCalls=\(readiness.callCount) "
                    + "events=\(claude.events) transferWaits=\(runAttemptTransferWaits) "
                    + "terminalCommitInProgress=\(session.terminalCommitInProgress) errors=\(errorTexts)"
            }

            /// Completes the turn sent last and waits until its terminal has committed, which
            /// restarts the idle timer.
            func completeSentTurn() async throws {
                let runtime = try XCTUnwrap(claude.runtimes.last)
                let turnID = try XCTUnwrap(claude.sentTurnIDs.last)
                await runtime.emit(.turnCompleted(turnID: turnID, status: .completed))
                let committed = await startupTestWaitBounded(seconds: 15) {
                    self.session.runState == .completed && !self.session.terminalCommitInProgress
                }
                guard committed else {
                    throw FixtureFailure(details: "the turn's terminal never committed; errors=\(errorTexts)")
                }
            }

            func runTurn(_ text: String) async throws {
                try await sendTurn(text)
                try await completeSentTurn()
            }

            /// Submits `text` as a manual turn and waits until its run has ended without reaching
            /// the provider.
            func submitAndAwaitFailure(_ text: String) async throws {
                let ticket = try submit(text)
                try await startupTestJoin(ticket.task)
                try await startupTestEventually { !self.session.runState.isActive && self.session.agentTask == nil }
            }
        }

        /// Builds a Claude fixture at the default setting and registers its teardown before any
        /// test step can throw.
        private func makeFixture() -> Fixture {
            let readiness = StartupTestGatedReadiness(gatedCalls: [])
            let controller = StartupTestCodexController(gatesStartup: false)
            let claude = StartupTestClaudeRecorder()
            let idle = StartupTestIdleEnvironment()
            let viewModel = startupTestMakeViewModel(
                storageRoot: storageRoot,
                readiness: readiness,
                controller: controller,
                claude: claude,
                idle: idle
            )
            let session = startupTestCodexSession()
            session.selectedAgent = .claudeCode
            let fixture = Fixture(
                viewModel: viewModel,
                session: session,
                readiness: readiness,
                controller: controller,
                claude: claude,
                idle: idle
            )
            addTeardownBlock { @MainActor in
                await fixture.tearDown()
            }
            return fixture
        }

        /// A fixture whose session has an earlier Claude conversation and no process, so its next
        /// message resumes `providerSessionID`.
        private func makeResumingFixture(providerSessionID: String) -> Fixture {
            let fixture = makeFixture()
            fixture.session.setItemsSilently(
                [
                    .user("what is the earlier fact?", sequenceIndex: 0),
                    .assistant("the earlier fact is 42", sequenceIndex: 1)
                ],
                reason: .persistedSessionHydration
            )
            fixture.session.nextSequenceIndex = 2
            fixture.session.providerSessionID = providerSessionID
            return fixture
        }

        private static func systemTexts(in session: AgentModeViewModel.TabSession) -> [String] {
            session.items.filter { $0.kind == .system }.map(\.text)
        }

        /// Waits until this tab's deadlines have made `expected.count` decisions and checks them.
        /// Decisions of replaced timers are left out unless `countingStale` is set.
        private func expectIdleOutcomes(
            _ expected: [Outcome],
            on fixture: Fixture,
            countingStale: Bool = false,
            _ label: String = "",
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            try await startupTestExpectIdleOutcomes(
                expected,
                in: { fixture.idleOutcomes },
                countingStale: countingStale,
                label,
                file: file,
                line: line
            )
        }

        private static func composerSubmitAttempt(for session: AgentModeViewModel.TabSession) -> AgentComposerSubmitAttempt {
            AgentComposerSubmitAttempt(
                id: UUID(),
                target: AgentComposerSubmitTarget(
                    tabID: session.tabID,
                    route: .existingAgentSession,
                    expectedSourceTabSessionIdentity: ObjectIdentifier(session),
                    expectedSourceAgentSessionID: nil,
                    expectedPersistentBindingIdentity: nil,
                    expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
                    expectedRunState: session.runState,
                    expectedRunID: session.runID,
                    expectedRunAttemptID: session.activeRunAttemptID,
                    expectedSubmissionToken: session.composerSubmissionToken,
                    expectedInitialStartLocation: nil
                ),
                inputRevision: 0,
                noticeRevision: 0,
                rawDraftSnapshot: "submitting"
            )
        }

        private static func acpSteeringInstruction(
            for session: AgentModeViewModel.TabSession
        ) -> AgentModeViewModel.TabSession.ACPSteeringInstruction {
            AgentModeViewModel.TabSession.ACPSteeringInstruction(
                id: UUID(),
                targetRunID: session.runID,
                targetRunAttemptID: session.activeRunAttemptID,
                providerText: "steer",
                interruptedPromptProviderText: nil,
                attachments: [],
                taggedFileAttachments: [],
                draftText: "steer",
                optimisticUserItemID: nil,
                createdAt: Date()
            )
        }
    }
#endif
