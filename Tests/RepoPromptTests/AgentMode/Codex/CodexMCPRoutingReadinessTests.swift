import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

#if DEBUG
    /// The pre-first-turn MCP routing boundary for a Codex child. A child whose RepoPrompt MCP
    /// routing confirms dispatches its first turn exactly once; one whose routing never confirms
    /// fails closed with one precise failed publication, no first turn, and no leftover bootstrap
    /// gate, routing waiter, or pending connection policy; a start cancelled during the routing wait
    /// dispatches nothing and reports no readiness failure. A started thread replaces the tab's
    /// saved thread only once its route is confirmed, and no other caller uses it before then.
    ///
    /// Starts go through the real submission path, run service, runner, coordinator, terminal
    /// barrier, `MCPBootstrapLease`, `HeadlessAgentConnectionGate`, and `ServerNetworkManager`
    /// policy machinery, with a fake Codex controller whose child never connects MCP. That machinery
    /// is process-global, so each test holds `MCPSharedServerTestLease` through its cleanup, uses a
    /// window no other suite uses, and cleans up only the run policies it installed.
    @MainActor
    final class CodexMCPRoutingReadinessTests: XCTestCase {
        private let testWindowID = 5_140_514
        private let codexClientName = AgentProviderKind.codexExec.mcpClientNameHint ?? "RepoPromptCE"
        private let routingTimeoutMessage = "Codex startup failed: MCP routing timed out before a child connection was observed."
        private let routingUnavailableMessage = "Codex startup failed: MCP routing was not confirmed for this run."
        private let savedThreadID = "saved-thread"
        private let savedRolloutPath = "/tmp/codex-routing-readiness-saved-rollout.jsonl"
        private let signInFailure = CodexNativeSessionController.Event.serverRequestIssue(.init(
            requestID: .int(2),
            method: "account/chatgptAuthTokens/refresh",
            kind: .authTokensRefreshFailed,
            message: "token refresh failed"
        ))
        private let signInRefusal = CodexAppServerClient.ClientError.requestFailed(
            .init(method: "turn/start", code: -32600, message: "external auth is active", data: nil, isAnswer: true)
        )
        private var storageRoot: URL!

        override func setUp() async throws {
            try await super.setUp()
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("CodexMCPRoutingReadinessTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            if let storageRoot {
                try? FileManager.default.removeItem(at: storageRoot)
            }
            storageRoot = nil
            try await super.tearDown()
        }

        func testRoutedStartupDispatchesTheFirstTurnOnce() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: true) { fixture in
                let ticket = try fixture.submit("first")
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
                XCTAssertEqual(ticket.phase, .accepted)
                XCTAssertEqual(fixture.errorTexts, [])
                XCTAssertEqual(fixture.session.runState, .running)
                XCTAssertEqual(fixture.publishedStates, [], "an in-flight routed turn published a terminal state")
                let runID = try XCTUnwrap(fixture.policies.runIDs.first)
                XCTAssertEqual(fixture.policies.runIDs, [runID], "the start installed more than one run policy")
                XCTAssertEqual(fixture.session.runID, runID)
            }
        }

        func testUnroutedStartupFailsOnceWithoutLeakingBootstrapState() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false) { fixture in
                let ticket = try fixture.submit("first")
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.controller.startOrResumeCount, 1)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], "the first turn fired without routing")
                XCTAssertEqual(ticket.phase, .rejected)
                XCTAssertEqual(fixture.errorTexts, [routingTimeoutMessage])
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(fixture.session.runState, .failed)
                XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.failureReason, .timeout)
                XCTAssertNil(fixture.session.codexController, "the unrouted controller was kept")

                let runID = try XCTUnwrap(fixture.policies.runIDs.first)
                try await assertNoBootstrapStateRemains(for: runID)
            }
        }

        func testCancellingTheRoutingWaitDispatchesNothingAndReportsNoFailure() async throws {
            // A routing timeout far beyond the test, so cancellation rather than the timeout ends
            // the wait.
            try await withRoutingFixture(routesOnPolicyInstall: false, routingTimeoutMs: 60000) { fixture in
                let ticket = try fixture.submit("first")
                let runID = try await awaitRoutingWait(fixture)

                await startupTestAwaitBounded("cancellation did not finish") {
                    await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                }
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], "a cancelled routing wait reached the first turn")
                XCTAssertEqual(ticket.phase, .cancelled)
                XCTAssertEqual(fixture.errorTexts, [], "cancellation was reported as a readiness failure")
                XCTAssertEqual(fixture.publishedStates, [.cancelled])
                XCTAssertEqual(fixture.session.runState, .cancelled)
                try await assertNoBootstrapStateRemains(for: runID)
            }

            // Cancelled after routing confirmed, while the route owner is still being checked.
            let ownerCheck = StartupTestHeldGate()
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                routingTimeoutMs: 60000,
                routeOwnerValidator: { _, _, _, _ in
                    await ownerCheck.wait()
                    return true
                }
            ) { fixture in
                let label = "cancelled during the route-owner check"
                fixture.cleanup.heldGates.append(ownerCheck)
                installSavedThread(on: fixture.session)
                let ticket = try fixture.submit("first")
                try await startupTestEventually { ownerCheck.isWaiting }
                let runID = try XCTUnwrap(fixture.policies.runIDs.first)

                let cancellation = startupTestRunTracked(
                    { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) },
                    in: fixture.cleanup.trackedOperations
                )
                try await startupTestEventually { ticket.task?.isCancelled == true }
                ownerCheck.release()
                try await startupTestJoin(ticket.task)
                try await startupTestEventually { cancellation.value }

                await assertSavedThreadKept(fixture, label)
                XCTAssertNil(fixture.session.codexController, "\(label): the unpublished controller was kept")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], label)
                XCTAssertEqual(fixture.errorTexts, [], "\(label): cancellation was reported as a readiness failure")
                XCTAssertEqual(fixture.publishedStates, [.cancelled], label)
                try await assertNoBootstrapStateRemains(for: runID)
            }
        }

        /// An archive ends the routing that a start waits for. The start is cancelled before, so the
        /// chat says that the message wasn't sent and has no error about the routing.
        func testArchivingDuringTheRoutingWaitReturnsTheMessageWithoutAnError() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false, routingTimeoutMs: 60000) { fixture in
                let ticket = try fixture.submit("first")
                let runID = try await awaitRoutingWait(fixture)
                fixture.viewModel.storeDraftText(for: fixture.tabID, "typed since")

                await fixture.viewModel.stopCodexStartsBeforeArchive(of: [fixture.tabID])
                await MCPRoutingWaiter.notifyFailed(runID: runID)
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.session.draftText, "first\ntyped since")
                XCTAssertEqual(fixture.session.items.map(\.isUnsentMessageNote), [true])
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
            }
        }

        /// A resumed thread whose route never confirms replaces nothing: what a save would write
        /// still names the saved thread, and the run fails once without a first turn. A restart
        /// outside a send, as a recovery makes, also stages its start behind one routing wait.
        func testUnroutedResumePublishesNothing() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false) { fixture in
                installSavedThread(on: fixture.session)

                let ticket = try fixture.submit("next")
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.controller.startOrResumeTargets.map { $0?.conversationID }, [savedThreadID])
                await assertSavedThreadKept(fixture)
                XCTAssertNil(fixture.session.codexNativeStartupDisposition)
                XCTAssertNil(fixture.session.codexController)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
                XCTAssertEqual(fixture.errorTexts, [routingTimeoutMessage])
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(fixture.session.runState, .failed)
            }

            try await withRoutingFixture(routesOnPolicyInstall: false, routingTimeoutMs: 60000) { fixture in
                let label = "restart outside a send"
                installSavedThread(on: fixture.session)
                fixture.controller.scriptedStarts = [.succeed(threadID: savedThreadID, rolloutPath: savedRolloutPath)]
                fixture.session.runState = .running
                fixture.session.beginRunAttempt(source: "codex-routing-readiness-restart")
                let coordinator = fixture.viewModel.test_codexCoordinator
                let restart = Task {
                    await coordinator.ensureCodexNativeSession(
                        session: fixture.session,
                        preserveExistingRunID: true
                    )
                }
                fixture.cleanup.join(restart)
                try await startupTestEventually { coordinator.test_hasPendingCodexStart(for: fixture.session) }
                let runID = try await awaitRoutingWait(fixture)
                let pendingPolicies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: codexClientName)
                XCTAssertEqual(pendingPolicies.count(where: { $0.runID == runID }), 1, "\(label): pending policies for the run")
                await assertSavedThreadKept(fixture, "\(label) while routing is pending")

                await MCPRoutingWaiter.notifyFailed(runID: runID)
                guard await startupTestJoinBounded(restart, "\(label): the restart did not finish") else { return }
                guard case .failed = await restart.value else {
                    return XCTFail("\(label): an unrouted restart did not fail")
                }
                await assertSavedThreadKept(fixture, label)
                XCTAssertNil(fixture.session.codexController, label)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [], label)
                fixture.session.runState = .idle
            }
        }

        /// A resume whose rollout is missing falls back to a fresh thread, but an unrouted fallback
        /// neither replaces the saved thread nor announces itself.
        func testUnroutedFreshFallbackKeepsTheSavedConversation() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false) { fixture in
                installSavedThread(on: fixture.session)
                fixture.controller.scriptedStarts = [
                    .missingRollout(rolloutPath: savedRolloutPath),
                    .succeed(threadID: "unrouted-fresh-thread")
                ]

                let ticket = try fixture.submit("next")
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.controller.startOrResumeTargets.map { $0?.conversationID }, [savedThreadID, nil])
                await assertSavedThreadKept(fixture)
                XCTAssertNil(fixture.session.codexNativeStartupDisposition)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
                XCTAssertEqual(fixture.errorTexts, [routingTimeoutMessage])
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(freshThreadNoticeCount(fixture), 0, "an unpublished fallback was announced")
            }
        }

        /// Routing confirmation is when a fresh fallback becomes the tab's thread: it is published
        /// once, with its notice and a reset resume-timeout count, and a later idle start reuses it.
        func testRoutedFreshFallbackCommitsTheNewIdentityOnce() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false, routingTimeoutMs: 60000) { fixture in
                installSavedThread(on: fixture.session)
                fixture.session.codexResumeTimeoutState = .init(
                    conversationID: savedThreadID,
                    rolloutPath: savedRolloutPath,
                    consecutiveTimeouts: 1
                )
                fixture.controller.scriptedStarts = [
                    .missingRollout(rolloutPath: savedRolloutPath),
                    .succeed(threadID: "routed-fresh-thread")
                ]
                let coordinator = fixture.viewModel.test_codexCoordinator
                let ticket = try fixture.submit("next")
                try await startupTestEventually { coordinator.test_hasPendingCodexStart(for: fixture.session) }
                let runID = try await awaitRoutingWait(fixture)
                await assertSavedThreadKept(fixture, "while routing is pending")
                XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 1)
                XCTAssertEqual(freshThreadNoticeCount(fixture), 0)

                await MCPRoutingWaiter.notifyRouted(runID: runID)
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.session.codexConversationID, "routed-fresh-thread")
                XCTAssertNil(fixture.session.codexRolloutPath, "a fresh thread has no rollout before its first turn")
                XCTAssertEqual(fixture.session.providerCleanupHandle?.conversationID, "routed-fresh-thread")
                XCTAssertEqual(fixture.session.codexNativeStartupDisposition, .resumeFellBackToFresh)
                XCTAssertFalse(fixture.session.codexNeedsReconnect)
                XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0)
                XCTAssertEqual(freshThreadNoticeCount(fixture), 1)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["next"])
                XCTAssertFalse(coordinator.test_hasPendingCodexStart(for: fixture.session))

                try await fixture.completeActiveTurn(turnID: "routed-fresh-turn")
                try await fixture.awaitCompletedTurn()
                _ = await coordinator.ensureCodexNativeSession(session: fixture.session)
                XCTAssertEqual(fixture.controller.startOrResumeCount, 2, "a later idle start restarted the committed thread")
                XCTAssertEqual(freshThreadNoticeCount(fixture), 1)
                await assertSavedThreadPublished(fixture, threadID: "routed-fresh-thread")
            }
        }

        /// A timeout while Codex opens the saved conversation never replaces it, however often it
        /// happens and whichever request timed out. Each failed send reports the timeout once and
        /// keeps the saved thread, and the next send resumes that thread under its own admission
        /// and its own route.
        func testRepeatedResumeTimeoutsKeepTheSavedThreadAndTheNextSendResumesIt() async throws {
            let cases: [(label: String, method: String, opening: String, underMCPControl: Bool)] = [
                ("thread/resume times out", "thread/resume", "Codex native resume failed:", true),
                ("skills/extraRoots/set times out", "skills/extraRoots/set", "Codex startup failed:", false)
            ]
            for testCase in cases {
                let label = testCase.label
                let controllers = StartupTestCodexControllerRecorder()
                controllers.scriptedStartsByController = [
                    [.requestTimeout(method: testCase.method)],
                    [.requestTimeout(method: testCase.method)],
                    [.succeed(threadID: savedThreadID, rolloutPath: savedRolloutPath)]
                ]
                let failure = "\(testCase.opening) \(testCase.method): Request timed out after 120.0s. "
                    + "No new thread was started, and the saved conversation is kept."
                let expectedErrors = [
                    "\(failure) Try again, or use Handoff to New Chat on a message to continue in a new chat.",
                    "\(failure) Codex has timed out repeatedly. Use Handoff to New Chat on a message to continue in a new chat, or try again later."
                ]
                try await withRoutingFixture(
                    routesOnPolicyInstall: false,
                    routingTimeoutMs: 60000,
                    controllers: controllers
                ) { fixture in
                    installSavedThread(on: fixture.session)
                    var registration: AgentRunSessionStore.Registration?
                    if testCase.underMCPControl {
                        registration = try await fixture.activateMCPControl(startPending: false)
                    }
                    if testCase.method == "thread/resume" {
                        // The first send's helper connects before its resume times out.
                        let policies = fixture.policies
                        fixture.controller.startupHook = { _ in
                            guard let firstRunID = policies.runIDs.first else {
                                return XCTFail("\(label): the first send installed no run policy")
                            }
                            await MCPRoutingWaiter.notifyRouted(runID: firstRunID)
                        }
                    }

                    for (index, text) in ["first", "second"].enumerated() {
                        let send = try XCTUnwrap(fixture.submit(text).task)
                        // A start that replaced the thread would wait for its own route, so the join
                        // is bounded and the targets show what the send started.
                        let finished = await startupTestJoinBounded(send, "\(label): the \(text) send did not finish")
                        XCTAssertEqual(
                            controllers.controllers.map { $0.startOrResumeTargets.map { $0?.conversationID } },
                            Array(repeating: [savedThreadID], count: index + 1),
                            "\(label): the \(text) send started something other than a resume of the saved thread"
                        )
                        guard finished else { return }
                        XCTAssertEqual(fixture.errorTexts, Array(expectedErrors.prefix(index + 1)), label)
                        XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, index + 1, label)
                        XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.failureReason, .resumeTimedOut, label)
                        if let registration {
                            XCTAssertEqual(
                                fixture.viewModel.mcpSnapshot(sessionID: fixture.sessionID)?.failureReason,
                                .resumeTimedOut,
                                "\(label): the live snapshot after the \(text) send"
                            )
                            let stored = await AgentRunSessionStore.snapshot(for: registration)
                            XCTAssertEqual(stored?.failureReason, .resumeTimedOut, "\(label): the stored snapshot after the \(text) send")
                        }
                        await assertSavedThreadKept(fixture, "\(label), after the \(text) send")
                    }
                    for errorText in fixture.errorTexts {
                        XCTAssertEqual(
                            AgentRunMCPSnapshot.FailureReason.classify(status: .failed, statusText: errorText),
                            .resumeTimedOut,
                            "\(label): the text rule doesn't recognize \(errorText)"
                        )
                    }

                    let coordinator = fixture.viewModel.test_codexCoordinator
                    let third = try fixture.submit("third")
                    try await startupTestEventually {
                        controllers.controllers.count == 3 && coordinator.test_hasPendingCodexStart(for: fixture.session)
                    }
                    let thirdRunID = try XCTUnwrap(fixture.policies.runIDs.last)
                    XCTAssertEqual(fixture.policies.runIDs.count, 3, label)
                    XCTAssertEqual(Set(fixture.policies.runIDs).count, 3, "\(label): two sends shared one admission")
                    _ = try await awaitRoutingWait(fixture, runID: thirdRunID)
                    XCTAssertEqual(
                        controllers.controllers.flatMap(\.startUserTurnTexts),
                        [],
                        "\(label): a turn was sent before the third send's route was confirmed"
                    )
                    await MCPRoutingWaiter.notifyRouted(runID: thirdRunID)
                    try await startupTestJoin(third.task)

                    await coordinator.pendingCodexRetirementTask(for: fixture.tabID)?.value
                    XCTAssertEqual(
                        controllers.controllers.prefix(2).map(\.shutdownCount),
                        [1, 1],
                        "\(label): a timed-out controller wasn't shut down exactly once"
                    )
                    let targets = controllers.controllers.flatMap(\.startOrResumeTargets)
                    XCTAssertEqual(targets.map { $0?.conversationID }, Array(repeating: savedThreadID, count: 3), label)
                    XCTAssertEqual(targets.map { $0?.rolloutPath }, Array(repeating: savedRolloutPath, count: 3), label)
                    XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), ["third"], label)
                    XCTAssertEqual(fixture.errorTexts, expectedErrors, label)
                    XCTAssertEqual(fixture.session.codexResumeTimeoutState.consecutiveTimeouts, 0, label)
                    XCTAssertEqual(freshThreadNoticeCount(fixture), 0, label)
                    await assertSavedThreadKept(fixture, "\(label), after the third send")
                }
            }
        }

        /// While a start waits for its route, every other caller is turned away before it changes
        /// anything; the start then publishes its thread once and sends its own first turn.
        func testCompetingCallersCannotUseAnUnpublishedStart() async throws {
            let authRecovery = CountingAuthRecovery()
            try await withRoutingFixture(routesOnPolicyInstall: true, authRecovery: authRecovery) { fixture in
                installSavedThread(on: fixture.session)
                let heldStart = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(heldStart)
                fixture.controller.startupHook = { _ in await heldStart.wait() }
                fixture.controller.scriptedStarts = [.succeed(threadID: "claimed-thread")]
                let session = fixture.session
                let coordinator = fixture.viewModel.test_codexCoordinator
                let ticket = try fixture.submit("first")
                try await startupTestEventually { heldStart.isWaiting }

                let ensure = Task { await coordinator.ensureCodexNativeSession(session: session) }
                fixture.cleanup.join(ensure)
                guard await startupTestJoinBounded(ensure, "a second ensure waited on the held start") else { return }
                if case .startupInProgress = await ensure.value {} else {
                    await XCTFail("a second ensure was not turned away: \(ensure.value)")
                }

                let waitDrainCalls = StartupTestCounter()
                coordinator.setActiveAgentRunWaitDrain { _, _, _, _ in
                    waitDrainCalls.value += 1
                    return true
                }
                // The runner sends into an active run without settling it on rejection.
                let send = Task {
                    await coordinator.sendCodexNativeMessage(
                        session: session,
                        text: "duplicate",
                        attachments: [],
                        terminalizeRejectedSend: false
                    )
                }
                fixture.cleanup.join(send)
                guard await startupTestJoinBounded(send, "a send waited on the held start") else { return }
                let sendOutcome = await send.value
                XCTAssertEqual(
                    sendOutcome,
                    .preDispatchRejected(message: "Codex did not send because thread routing is still being confirmed.")
                )
                XCTAssertEqual(waitDrainCalls.value, 0, "a rejected send woke child agent_run.wait scopes")

                let routingMessage = "Wait for Codex routing confirmation before using a native command."
                for command in [CodexAgentModeCoordinator.NativeSlashCommand.compact, .goal] {
                    let execution = Task {
                        await coordinator.executeNativeSlashCommand(command, argumentsText: "", session: session, compactionID: nil)
                    }
                    fixture.cleanup.join(execution)
                    guard await startupTestJoinBounded(execution, "/\(command.rawValue) waited on the held start") else { return }
                    let result = await execution.value
                    XCTAssertEqual(result, .failed(routingMessage), "/\(command.rawValue)")
                }

                let recovery = Task { await coordinator.test_attemptCodexStallRecovery(session: session) }
                fixture.cleanup.join(recovery)
                guard await startupTestJoinBounded(recovery, "stall recovery waited on the held start") else { return }
                let recoveryFailed = await recovery.value
                XCTAssertFalse(recoveryFailed, "stall recovery reported the held start unrecoverable")
                XCTAssertEqual(fixture.controller.snapshotReadCount, 0, "stall recovery probed the held start's thread")

                await coordinator.test_handleCodexNativeEvent(
                    signInFailure,
                    session: session,
                    sourceController: fixture.controller
                )
                XCTAssertEqual(authRecovery.refreshCount, 0, "auth recovery refreshed during the held start")

                XCTAssertEqual(fixture.controller.startOrResumeTargets.map { $0?.conversationID }, [savedThreadID])
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
                await assertSavedThreadKept(fixture, "while the start is held")

                heldStart.release()
                try await startupTestJoin(ticket.task)
                XCTAssertEqual(session.codexConversationID, "claimed-thread")
                XCTAssertEqual(fixture.controller.startOrResumeCount, 1)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            }
        }

        /// A recovered auth retry that loses the startup claim fails visibly instead of treating
        /// the pending turn as handled or publishing the competing start's thread.
        func testManagedAuthRetryFailsWhenCompetingStartupClaimsBeforeReplay() async throws {
            let refreshGate = StartupTestHeldGate()
            let authRecovery = CountingAuthRecovery(gate: refreshGate)
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [
                [],
                [.succeed(threadID: "competing-start-thread")]
            ]
            let message = "auth retry turn"
            let replayBlockedMessage = "Codex authentication was refreshed, but the message was not resent because another Codex startup was still confirming thread routing. Send it again."

            try await withRoutingFixture(
                routesOnPolicyInstall: false,
                routingTimeoutMs: 60000,
                controllers: controllers,
                authRecovery: authRecovery
            ) { fixture in
                fixture.cleanup.heldGates.append(refreshGate)
                let first = try fixture.submit(message)
                let runID = try await awaitRoutingWait(fixture)
                await MCPRoutingWaiter.notifyRouted(runID: runID)
                try await startupTestJoin(first.task)

                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [message])
                XCTAssertEqual(fixture.session.codexPendingAuthRetryTurn?.text, message)
                await MCPRoutingWaiter.cleanup(runID: runID)

                let coordinator = fixture.viewModel.test_codexCoordinator
                let recovery = Task {
                    await coordinator.test_handleCodexNativeEvent(
                        signInFailure,
                        session: fixture.session,
                        sourceController: fixture.controller
                    )
                }
                fixture.cleanup.join(recovery)
                try await startupTestEventually { refreshGate.isWaiting }
                XCTAssertEqual(authRecovery.refreshCount, 1)

                // A reconnecting caller takes the startup claim and holds it at route confirmation.
                fixture.session.codexNeedsReconnect = true
                let competingStart = Task {
                    await coordinator.ensureCodexNativeSession(session: fixture.session)
                }
                fixture.cleanup.join(competingStart)
                try await startupTestEventually {
                    controllers.controllers.count == 2
                        && coordinator.test_hasPendingCodexStart(for: fixture.session)
                }
                let competingRunID = try XCTUnwrap(fixture.policies.runIDs.last)
                _ = try await awaitRoutingWait(fixture, runID: competingRunID)

                XCTAssertEqual(fixture.session.codexConversationID, "startup-ticket-test")
                XCTAssertEqual(controllers.controllers[1].startUserTurnTexts, [])

                refreshGate.release()
                guard await startupTestJoinBounded(
                    recovery,
                    "managed-auth recovery did not settle while the competing startup held its claim"
                ) else { return }

                XCTAssertEqual(fixture.session.runState, .failed)
                XCTAssertEqual(fixture.errorTexts, [replayBlockedMessage])
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [message])
                XCTAssertEqual(
                    fixture.session.codexConversationID,
                    "startup-ticket-test",
                    "managed-auth recovery published the competing startup's thread"
                )

                await MCPRoutingWaiter.notifyFailed(runID: competingRunID)
                guard await startupTestJoinBounded(
                    competingStart,
                    "the competing startup did not finish after its routing gate was released"
                ) else { return }

                XCTAssertEqual(fixture.session.runState, .failed)
                XCTAssertEqual(fixture.errorTexts, [replayBlockedMessage])
                XCTAssertEqual(fixture.session.codexConversationID, "startup-ticket-test")
                XCTAssertNotEqual(fixture.session.codexConversationID, "competing-start-thread")
            }
        }

        /// A run that took the chat over while an earlier run's sign-in was being refreshed isn't
        /// touched by that refresh: it goes on, its message isn't sent a second time, and it doesn't
        /// fail with the earlier run's reason.
        func testLateSignInRefreshLeavesTheRunThatReplacedItsOwnAlone() async throws {
            for result in [CodexManagedAuthRefreshResult.recovered(account: nil), .requiresUserLogin(message: "Sign in again.")] {
                let refreshGate = StartupTestHeldGate()
                let controllers = StartupTestCodexControllerRecorder()
                try await withRoutingFixture(
                    routesOnPolicyInstall: true,
                    controllers: controllers,
                    authRecovery: CountingAuthRecovery(gate: refreshGate, result: result)
                ) { fixture in
                    fixture.cleanup.heldGates.append(refreshGate)
                    let first = try fixture.submit("first")
                    try await startupTestJoin(first.task)
                    let recovery = Task {
                        await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                            signInFailure,
                            session: fixture.session,
                            sourceController: fixture.controller
                        )
                    }
                    fixture.cleanup.join(recovery)
                    try await startupTestEventually { refreshGate.isWaiting }

                    try await startupTestSettle(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                    let second = try fixture.submit("second")
                    try await startupTestJoin(second.task)
                    refreshGate.release()
                    guard await startupTestJoinBounded(recovery, "\(result): the late recovery didn't finish") else { return }

                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["first"], ["second"]], "\(result)")
                    XCTAssertEqual(fixture.session.runState, .running, "\(result)")
                    XCTAssertEqual(fixture.errorTexts, [], "\(result)")
                }
            }
        }

        /// A sign-in failure during a turn arrives in the task that reads Codex's events, and its repair
        /// replaces the connection which that task reads. The message still goes out once more, on the
        /// new connection, also when the send itself fails during the refresh, because the reconnect closed
        /// its connection, or only after the message went out again. A follow-up typed during the refresh comes back instead of taking its
        /// place. An attempt gets one refresh, so a second sign-in failure ends the run, even while the
        /// message is still on its way.
        func testSignInFailureDuringATurnResendsTheMessageOnceAndASecondOneEndsTheRun() async throws {
            enum SendFailure: CaseIterable {
                case none
                case duringTheRefresh
                case afterTheReconnect
                case afterTheResend
            }
            for sendFailure in SendFailure.allCases {
                let label = "send failure: \(sendFailure)"
                let refreshGate = StartupTestHeldGate()
                let authRecovery = CountingAuthRecovery(gate: refreshGate)
                let controllers = StartupTestCodexControllerRecorder()
                try await withRoutingFixture(
                    routesOnPolicyInstall: true,
                    controllers: controllers,
                    authRecovery: authRecovery
                ) { fixture in
                    let sendHold = StartupTestHeldGate()
                    let resendHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(contentsOf: [refreshGate, sendHold, resendHold])
                    let events = AsyncStream<CodexNativeSessionController.Event>.makeStream()
                    fixture.controller.liveEvents = events
                    if sendFailure != .none {
                        fixture.controller.startUserTurnHold = sendHold
                        fixture.controller.startUserTurnError = signInRefusal
                    }
                    let first = try fixture.submit("first")
                    try await startupTestEventually { fixture.controller.startUserTurnTexts == ["first"] }
                    if sendFailure == .none {
                        try await startupTestJoin(first.task)
                    }

                    events.continuation.yield(signInFailure)
                    try await startupTestEventually { refreshGate.isWaiting }
                    if sendFailure == .none {
                        XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "follow-up", tabID: fixture.tabID), .submitted)
                        try await startupTestEventually { !fixture.session.codexDispatchSerialGate.hasOutstandingTicket }
                        XCTAssertEqual(fixture.session.draftText, "follow-up")
                        // What the Agent Mode view does when it disappears. Its runs go on.
                        fixture.viewModel.test_codexCoordinator.stop()
                    }
                    if sendFailure == .duringTheRefresh {
                        sendHold.release()
                        try await startupTestEventually { fixture.controller.failedStartUserTurnCount == 1 }
                    } else {
                        controllers.configure = { $0.startUserTurnHold = resendHold }
                    }
                    let errorsBeforeResend = fixture.errorTexts
                    refreshGate.release()
                    let resent = await startupTestWaitBounded {
                        controllers.controllers.map(\.startUserTurnTexts) == [["first"], ["first"]]
                    }
                    XCTAssertTrue(resent, "\(label): \(controllers.controllers.map(\.startUserTurnTexts))")
                    guard resent, let replacement = controllers.controllers.last else { return }
                    if sendFailure == .afterTheResend {
                        resendHold.release()
                        try await startupTestEventually { fixture.session.runningStatusText == "Waiting for response…" }
                    }
                    if sendFailure == .afterTheReconnect || sendFailure == .afterTheResend {
                        sendHold.release()
                        try await startupTestEventually { fixture.controller.failedStartUserTurnCount == 1 }
                        resendHold.release()
                    }
                    try await startupTestJoin(first.task)
                    XCTAssertEqual(first.phase, .accepted, label)
                    XCTAssertEqual(fixture.session.runState, .running, label)
                    XCTAssertNotNil(fixture.session.activeRunOwnership, label)
                    XCTAssertEqual(fixture.errorTexts, errorsBeforeResend, label)

                    try await startupTestSettle(on: fixture) {
                        await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                            self.signInFailure,
                            session: fixture.session,
                            sourceController: replacement
                        )
                    }
                    XCTAssertEqual(fixture.session.runState, .failed, label)
                    XCTAssertEqual(fixture.errorTexts, errorsBeforeResend + ["token refresh failed"], label)
                    XCTAssertEqual(authRecovery.refreshCount, 1, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["first"], ["first"]], label)
                }
            }
        }

        /// Codex can leave the message that goes out again unanswered. The run's watchdog then reads the
        /// thread, also when the Agent Mode view has disappeared. The waiting send doesn't end the run
        /// before that. If the thread can't be read either, nothing shows that Codex has the message, so the
        /// run fails and a handoff that went with the message stays for the next one.
        func testWatchdogSettlesAnUnansweredResend() async throws {
            for threadIsReadable in [true, false] {
                let label = threadIsReadable ? "readable thread" : "unreadable thread"
                try await withWatchdogFixture(authRecovery: CountingAuthRecovery()) { fixture, controllers in
                    let session = fixture.session
                    let resendHold = StartupTestHeldGate()
                    let shutdownHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(contentsOf: [resendHold, shutdownHold])
                    session.pendingHandoff = .init(payload: "handoff", createdAt: Date())
                    fixture.controller.startUserTurnError = signInRefusal
                    controllers.configure = { [first = fixture.controller] controller in
                        guard controller !== first else { return }
                        controller.startUserTurnHold = resendHold
                        controller.startUserTurnError = CodexAppServerClient.ClientError.processNotRunning
                        controller.snapshotError = CodexAppServerClient.ClientError.processNotRunning
                    }
                    let first = try fixture.submit("first")
                    try await startupTestEventually { controllers.controllers.map(\.startUserTurnTexts.count) == [1, 1] }

                    fixture.viewModel.setAgentModeActive(false)
                    controllers.configure = { controller in
                        controller.snapshotActiveTurnID = "resent-turn"
                        controller.snapshotError = threadIsReadable ? nil : CodexAppServerClient.ClientError.processNotRunning
                    }
                    controllers.shutdownHold = shutdownHold
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { shutdownHold.isWaiting }
                    resendHold.release()
                    try await startupTestEventually { controllers.controllers[1].failedStartUserTurnCount == 1 }
                    shutdownHold.release()
                    try await startupTestJoin(first.task)

                    XCTAssertEqual(first.phase, threadIsReadable ? .accepted : .rejected, label)
                    XCTAssertEqual(session.runState, threadIsReadable ? .running : .failed, label)
                    XCTAssertEqual(session.activeRunOwnership != nil, threadIsReadable, label)
                    XCTAssertEqual(fixture.publishedStates, threadIsReadable ? [] : [.failed], label)
                    XCTAssertEqual(session.pendingHandoff.payload, threadIsReadable ? nil : "handoff", label)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend, label)
                    XCTAssertEqual(fixture.errorTexts, threadIsReadable ? [] : [
                        "Codex may have received this message.",
                        "Repo Prompt could not verify whether the Codex run is still active. Reconnect required."
                    ], label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 1, 0], label)
                    if !threadIsReadable {
                        let next = try fixture.submit("next")
                        try await startupTestJoin(next.task)
                        let sent = try XCTUnwrap(controllers.controllers.last?.startUserTurnTexts.last)
                        XCTAssertTrue(sent.contains("handoff") && sent.contains("next"), sent)
                    }
                }
            }
        }

        /// After the watchdog failed the run of a message that went out again, a reply to either request comes
        /// too late. The run stays failed, and the handoff waits for the next message.
        func testLateReplyAfterAnUnansweredResendKeepsTheFailure() async throws {
            for firstRequestReplies in [true, false] {
                let label = firstRequestReplies ? "the first request" : "the resend"
                try await withWatchdogFixture(authRecovery: CountingAuthRecovery()) { fixture, controllers in
                    let session = fixture.session
                    let requestHold = StartupTestHeldGate()
                    let resendHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(contentsOf: [requestHold, resendHold])
                    session.pendingHandoff = .init(payload: "handoff", createdAt: Date())
                    if firstRequestReplies {
                        fixture.controller.startUserTurnHold = requestHold
                    } else {
                        fixture.controller.startUserTurnError = signInRefusal
                    }
                    controllers.configure = { [first = fixture.controller] controller in
                        guard controller !== first else { return }
                        controller.startUserTurnHold = resendHold
                        controller.snapshotLatestTerminalTurnID = "earlier"
                        controller.snapshotLatestTurnStatus = .completed
                    }
                    let first = try fixture.submit("first")
                    if firstRequestReplies {
                        try await startupTestEventually { requestHold.isWaiting }
                        let recovery = Task {
                            await fixture.handle(self.signInFailure, from: fixture.controller)
                        }
                        fixture.cleanup.join(recovery)
                    }
                    try await startupTestEventually { resendHold.isWaiting }
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { !session.runState.isActive && !session.terminalCommitInProgress }
                    let revision = try XCTUnwrap(session.lastTerminalCommitRevision, label)
                    XCTAssertEqual(revision.terminalState, .failed, label)

                    resendHold.release()
                    requestHold.release()
                    try await startupTestJoin(first.task)
                    XCTAssertEqual(first.phase, .rejected, label)
                    XCTAssertEqual(session.lastTerminalCommitRevision, revision, label)
                    XCTAssertEqual(fixture.publishedStates, [.failed], label)
                    XCTAssertEqual(session.pendingHandoff.payload, "handoff", label)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 1, 0], label)
                }
            }
        }

        /// A reconnect can find that the turn of an unanswered message failed because the sign-in expired. The
        /// message then goes out once more, and its run goes on with that turn, whether Codex reports the turn
        /// before it answers the request or later. The watchdog leaves the run alone while the sign-in is
        /// refreshed, also when it can't read the thread.
        func testSignInFailureFoundByTheReconnectSendsTheMessageAgain() async throws {
            let cases: [(label: String, turnIsReportedFirst: Bool, readFailsDuringTheRefresh: Bool)] = [
                ("turn before reply", true, false),
                ("reply before turn", false, false),
                ("unreadable thread during the refresh", true, true)
            ]
            for (label, turnIsReportedFirst, readFailsDuringTheRefresh) in cases {
                let refreshHold = StartupTestHeldGate()
                try await withWatchdogFixture(authRecovery: CountingAuthRecovery(gate: refreshHold)) { fixture, controllers in
                    fixture.cleanup.heldGates.append(refreshHold)
                    let session = fixture.session
                    let registration = try await fixture.activateMCPControl(startPending: false)
                    let (ticket, hold) = try await fixture.holdUnansweredStart(reportedTurnID: "ours")
                    let readHold = StartupTestHeldGate()
                    let resendHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(contentsOf: [readHold, resendHold])
                    fixture.controller.snapshotActiveTurnID = "ours"
                    controllers.configure = { controller in
                        controller.snapshotActiveTurnID = "ours"
                        controller.snapshotError = readFailsDuringTheRefresh ? CodexAppServerClient.ClientError.processNotRunning : nil
                        controller.snapshotHold = readHold
                        controller.startUserTurnHold = resendHold
                    }
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { readHold.isWaiting }
                    hold.release()
                    try await startupTestEventually { fixture.controller.failedStartUserTurnCount == 1 }
                    let failure = CodexNativeSessionController.Event.turnCompleted(
                        turnID: "ours", status: .failed, failure: .init(message: "external auth is active")
                    )
                    if readFailsDuringTheRefresh {
                        // The completion of a turn that this connection reported isn't held for the watchdog.
                        await fixture.handle(.turnStarted(turnID: "ours"))
                        fixture.cleanup.join(Task { await fixture.handle(failure) })
                        try await startupTestEventually { refreshHold.isWaiting }
                    } else {
                        await fixture.handle(failure)
                        refreshHold.release()
                    }
                    readHold.release()
                    let runEnded = await startupTestWaitBounded(seconds: 0.2) { !session.runState.isActive }
                    XCTAssertFalse(runEnded, "\(label): the watchdog ended the run during the sign-in recovery")
                    refreshHold.release()
                    try await startupTestEventually { resendHold.isWaiting }
                    if turnIsReportedFirst {
                        await fixture.handle(.turnStarted(turnID: "resent"))
                    }
                    resendHold.release()
                    try await startupTestJoin(ticket.task)
                    XCTAssertEqual(ticket.phase, .accepted, label)
                    XCTAssertEqual(session.activeRunOwnership, ticket.ownership, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 0, 1], label)

                    if !turnIsReportedFirst {
                        await fixture.handle(.turnStarted(turnID: "resent"))
                    }
                    await fixture.handle(.turnCompleted(turnID: "resent", status: .completed))
                    XCTAssertEqual(fixture.publishedStates, [.completed], label)
                    let stored = await AgentRunSessionStore.snapshot(for: registration)
                    XCTAssertEqual(stored?.status, .completed, label)
                }
            }
        }

        /// A sign-in refresh can take longer than the watchdog waits. The watchdog leaves the connection alone
        /// until then, and the message goes out once more after the refresh.
        func testWatchdogWaitsForASignInRefresh() async throws {
            let refreshHold = StartupTestHeldGate()
            try await withWatchdogFixture(authRecovery: CountingAuthRecovery(gate: refreshHold)) { fixture, controllers in
                let session = fixture.session
                fixture.cleanup.heldGates.append(refreshHold)
                fixture.controller.startUserTurnError = signInRefusal
                let ticket = try fixture.submit("first")
                try await startupTestEventually { refreshHold.isWaiting }
                let wasReplaced = await startupTestWaitBounded(seconds: 0.3) {
                    session.codexWatchdogState.lastProgressAt = .distantPast
                    session.codexWatchdogState.suppressUntil = nil
                    return controllers.controllers.count > 1
                }
                XCTAssertFalse(wasReplaced, "the watchdog replaced the connection during the refresh")
                refreshHold.release()
                try await startupTestJoin(ticket.task)
                XCTAssertEqual(ticket.phase, .accepted)
                XCTAssertEqual(session.runState, .running)
                XCTAssertEqual(fixture.publishedStates, [])
                XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 1])
            }
        }

        /// When Codex never answers a message, the watchdog reconnects and reads the thread. An idle thread
        /// can end with an earlier turn, whose result isn't this message's. Only the message's own turn gives
        /// its run a result, whatever that is, and a reply that comes later doesn't change it.
        func testIdleWatchdogUsesOnlyTheSubmittedTurn() async throws {
            typealias Case = (
                label: String,
                reportedTurnID: String?,
                finishedTurnID: String?,
                finishedStatus: CodexNativeSessionController.TurnStatus,
                runningTurnID: String?,
                repliesLate: Bool,
                result: AgentSessionRunState,
                phase: AgentRunStartupTicket.Phase
            )
            let cases: [Case] = [
                ("no turn reported", nil, "earlier", .completed, nil, true, .failed, .rejected),
                ("no finished turn named", "ours", nil, .completed, nil, false, .failed, .rejected),
                ("an earlier turn finished last", "ours", "earlier", .completed, nil, false, .failed, .rejected),
                ("own turn completed", "ours", "ours", .completed, nil, false, .completed, .accepted),
                ("own turn completed and another one runs", "ours", "ours", .completed, "later", false, .completed, .accepted),
                ("own turn failed", "ours", "ours", .failed, nil, true, .failed, .rejected),
                ("own turn interrupted", "ours", "ours", .interrupted, nil, false, .cancelled, .cancelled)
            ]
            for testCase in cases {
                let label = testCase.label
                try await withWatchdogFixture { fixture, controllers in
                    let session = fixture.session
                    let registration = try await fixture.activateMCPControl(startPending: false)
                    let (ticket, hold) = try await fixture.holdUnansweredStart(
                        reportedTurnID: testCase.reportedTurnID,
                        fails: !testCase.repliesLate
                    )
                    let publicationHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(publicationHold)
                    fixture.publications.hold = publicationHold
                    controllers.configure = { controller in
                        controller.snapshotLatestTerminalTurnID = testCase.finishedTurnID
                        controller.snapshotLatestTurnStatus = testCase.finishedStatus
                        controller.snapshotActiveTurnID = testCase.runningTurnID
                    }
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { publicationHold.isWaiting }
                    let revision = try XCTUnwrap(session.lastTerminalCommitRevision, label)
                    XCTAssertEqual(revision.ownership, ticket.ownership, label)
                    XCTAssertEqual(revision.terminalState, testCase.result, label)
                    XCTAssertEqual(
                        session.items.contains { $0.text.contains("confirmed that Codex completed") },
                        testCase.result == .completed,
                        label
                    )

                    // The result is decided but not published yet.
                    hold.release()
                    try await startupTestJoin(ticket.task)
                    XCTAssertEqual(ticket.phase, testCase.phase, label)
                    publicationHold.release()
                    try await startupTestEventually { !session.terminalCommitInProgress }

                    XCTAssertEqual(session.lastTerminalCommitRevision, revision, label)
                    XCTAssertEqual(fixture.publishedStates, [testCase.result], label)
                    let stored = await AgentRunSessionStore.snapshot(for: registration)
                    XCTAssertEqual(stored?.status, testCase.result.mcpTerminalSnapshotStatus, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 0], label)
                }
            }
        }

        /// When the new connection shows the message's turn still running, the run goes on under the same
        /// owner, however the first request ends, and the waiting agent gets that turn's result once. The turn
        /// can come from the thread or, if that can't be read, from an event of the new connection.
        func testUnansweredStartKeepsItsAttemptDuringReconnect() async throws {
            enum RequestEnd: CaseIterable {
                case failsDuringShutdown
                case failsAfterReconnect
                case repliesAfterTurnWasReported
            }
            for requestEnd in RequestEnd.allCases {
                let label = "\(requestEnd)"
                try await withWatchdogFixture { fixture, controllers in
                    let session = fixture.session
                    let registration = try await fixture.activateMCPControl(startPending: false)
                    let (ticket, hold) = try await fixture.holdUnansweredStart(
                        reportedTurnID: requestEnd == .failsAfterReconnect ? "live" : nil,
                        fails: requestEnd != .repliesAfterTurnWasReported
                    )
                    let owner = try XCTUnwrap(ticket.ownership, label)
                    let shutdownHold = StartupTestHeldGate()
                    let readHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(contentsOf: [shutdownHold, readHold])
                    controllers.shutdownHold = shutdownHold
                    controllers.configure = { controller in
                        controller.snapshotHold = readHold
                        if requestEnd == .repliesAfterTurnWasReported {
                            controller.snapshotError = CodexAppServerClient.ClientError.processNotRunning
                        } else {
                            // A page without the older turns is enough for a turn that the old connection named.
                            controller.fullSnapshot = snapshot(hasCompleteTurnMetadata: requestEnd != .failsAfterReconnect)
                        }
                    }
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { shutdownHold.isWaiting }
                    if requestEnd == .failsDuringShutdown {
                        hold.release()
                        try await startupTestEventually { fixture.controller.failedStartUserTurnCount == 1 }
                        let gaveUp = await startupTestWaitBounded(seconds: 0.2) { !ticket.isUnresolved }
                        XCTAssertFalse(gaveUp, "\(label): the send ended before the watchdog decided")
                    }
                    shutdownHold.release()
                    try await startupTestEventually { readHold.isWaiting }
                    if requestEnd == .repliesAfterTurnWasReported {
                        await fixture.handle(.turnStarted(turnID: "live"))
                    }
                    readHold.release()
                    try await startupTestEventually { session.codexAuthoritativeActiveTurn?.turnID == "live" }
                    hold.release()
                    try await startupTestJoin(ticket.task)
                    XCTAssertEqual(ticket.phase, .accepted, label)
                    XCTAssertEqual(session.activeRunOwnership, owner, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 0], label)
                    XCTAssertEqual(fixture.errorTexts, [], label)
                    XCTAssertEqual(fixture.publishedStates, [], label)

                    await fixture.handle(.turnCompleted(turnID: "live", status: .completed))
                    XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner, label)
                    XCTAssertEqual(fixture.publishedStates, [.completed], label)
                    let stored = await AgentRunSessionStore.snapshot(for: registration)
                    XCTAssertEqual(stored?.status, .completed, label)
                }
            }
        }

        /// The old process can take long to exit after a reconnect began. A stop in that time ends the run
        /// once and the send at once. The next message is accepted then, and goes out when the old process is
        /// gone.
        func testStopDuringAHeldReconnectLetsTheNextMessageIn() async throws {
            try await withWatchdogFixture { fixture, controllers in
                let (stopped, hold) = try await fixture.holdUnansweredStart()
                let shutdownHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(shutdownHold)
                controllers.shutdownHold = shutdownHold
                try await fixture.stopDuringReconnect(stopped, request: hold, boundary: shutdownHold)

                let startsWaiting = StartupTestCounter()
                fixture.viewModel.test_codexCoordinator.test_controllerPreparationWillAwaitRetirement = { _ in startsWaiting.value += 1 }
                let next = try fixture.submit("after the stop")
                let wasAdmitted = await startupTestWaitBounded { startsWaiting.value == 1 }
                XCTAssertTrue(wasAdmitted, "the next message was turned away: \(fixture.errorTexts)")
                XCTAssertTrue(shutdownHold.isWaiting)
                XCTAssertEqual(controllers.controllers.count, 1, "a process started before the old one had exited")

                shutdownHold.release()
                try await startupTestJoin(next.task)
                XCTAssertEqual(next.phase, .accepted)
                XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["next"], ["after the stop"]])
                XCTAssertEqual(fixture.publishedStates, [.cancelled])
                XCTAssertEqual(fixture.errorTexts, ["Codex may have received this message."])
            }
        }

        /// A reconnect can wait long for its new process, or for a refresh when it finds that the sign-in
        /// expired. A stop in that time ends the send of the unanswered message at once. The refresh doesn't
        /// hold back the next message either.
        func testStopWhileAReconnectWaitsEndsTheSend() async throws {
            for waitsForSignIn in [false, true] {
                let label = waitsForSignIn ? "sign-in refresh" : "process start"
                let waitHold = StartupTestHeldGate()
                try await withWatchdogFixture(authRecovery: CountingAuthRecovery(gate: waitHold)) { fixture, controllers in
                    let session = fixture.session
                    fixture.cleanup.heldGates.append(waitHold)
                    let (stopped, hold) = try await fixture.holdUnansweredStart()
                    controllers.configure = { [signInRefusal] controller in
                        if waitsForSignIn {
                            controller.startupError = signInRefusal
                        } else {
                            controller.startupHook = { _ in await waitHold.wait() }
                        }
                    }
                    try await fixture.stopDuringReconnect(stopped, request: hold, boundary: waitHold, label: label)

                    @MainActor func claimIsReleased() -> Bool {
                        !fixture.viewModel.test_codexCoordinator.test_hasCodexStartupClaim(for: session)
                    }
                    if waitsForSignIn {
                        let wasReleased = await startupTestWaitBounded(until: claimIsReleased)
                        XCTAssertTrue(wasReleased, "the next message would be turned away")
                        controllers.configure = { _ in }
                        let next = try fixture.submit("after the stop")
                        try await startupTestJoin(next.task)
                        XCTAssertEqual(next.phase, .accepted, "the next message was turned away: \(fixture.errorTexts)")
                        XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["next"], [], ["after the stop"]])
                    }
                    XCTAssertTrue(waitHold.isWaiting, label)
                    waitHold.release()
                    try await startupTestEventually { claimIsReleased() }
                }
            }
        }

        /// When the reconnect doesn't show that Codex has the message, the run fails once with a message that
        /// says so. The chat keeps its thread, and a handoff that went with the message goes out once with the
        /// next one.
        func testUnverifiedStartKeepsTheHandoffForTheNextMessage() async throws {
            enum Finding: CaseIterable {
                case unreadableThread
                case partialPage
                case unnamedTurn
                case otherTurn
                case twoTurns
                case unfinishedTurnOnAnIdleThread
                case ownUnfinishedTurnOnAnIdleThread
                case otherTurnCompletesDuringTheRead
                case unnamedTurnCompletesDuringTheRead
                case otherThreadRead
                case otherThreadResumed
                case turnCompletesInAnotherResumedThread
                case noThreadToResume

                /// The turn that the first connection reported for the message.
                var ownTurnID: String? {
                    switch self {
                    case .otherTurn, .ownUnfinishedTurnOnAnIdleThread, .otherTurnCompletesDuringTheRead: "ours"
                    default: nil
                    }
                }
            }
            for finding in Finding.allCases {
                let label = "\(finding)"
                try await withWatchdogFixture { fixture, controllers in
                    let session = fixture.session
                    session.pendingHandoff = .init(payload: "carried-context", createdAt: Date())
                    let (ticket, hold) = try await fixture.holdUnansweredStart(reportedTurnID: finding.ownTurnID)
                    if finding == .noThreadToResume {
                        session.codexConversationID = nil
                    }
                    let readHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(readHold)
                    let savedThreadID = session.codexConversationID
                    let savedHandle = session.providerCleanupHandle
                    controllers.configure = { controller in
                        controller.fullSnapshot = snapshot()
                        switch finding {
                        case .unreadableThread:
                            controller.snapshotError = CodexAppServerClient.ClientError.processNotRunning
                        case .partialPage:
                            controller.fullSnapshot = snapshot(hasCompleteTurnMetadata: false)
                        case .unnamedTurn:
                            controller.fullSnapshot = snapshot(activeTurnIDs: [])
                        case .otherTurn, .noThreadToResume:
                            break
                        case .twoTurns:
                            controller.fullSnapshot = snapshot(activeTurnIDs: ["earlier", "live"])
                        case .unfinishedTurnOnAnIdleThread:
                            controller.fullSnapshot = snapshot(isActive: false)
                        case .ownUnfinishedTurnOnAnIdleThread:
                            controller.fullSnapshot = snapshot(isActive: false, activeTurnIDs: ["ours"])
                        case .otherTurnCompletesDuringTheRead, .unnamedTurnCompletesDuringTheRead:
                            controller.fullSnapshot = snapshot(isActive: false, activeTurnIDs: [])
                            controller.snapshotHold = readHold
                        case .otherThreadRead:
                            controller.fullSnapshot = snapshot(threadID: "other-thread")
                        case .otherThreadResumed:
                            controller.scriptedStarts = [.succeed(threadID: "other-thread")]
                        case .turnCompletesInAnotherResumedThread:
                            controller.scriptedStarts = [.succeed(threadID: "other-thread")]
                            controller.startupHook = { [weak controller] _ in
                                // The hook holds the fixture, whose view model would otherwise outlive the test.
                                controller?.startupHook = nil
                                try await fixture.completeActiveTurn(turnID: "other", on: controller)
                            }
                        }
                    }
                    try await startupTestLetWatchdogRecover(session)
                    if finding == .otherTurnCompletesDuringTheRead || finding == .unnamedTurnCompletesDuringTheRead {
                        try await startupTestEventually { readHold.isWaiting }
                        try await fixture.completeActiveTurn(
                            turnID: finding == .otherTurnCompletesDuringTheRead ? "other" : nil,
                            on: controllers.controllers.last
                        )
                        readHold.release()
                    }
                    let ended = await startupTestWaitBounded { !session.runState.isActive && !session.terminalCommitInProgress }
                    XCTAssertTrue(ended, "\(label): the watchdog left the run open")
                    hold.release()
                    try await startupTestJoin(ticket.task)
                    XCTAssertEqual(ticket.phase, .rejected, label)
                    XCTAssertEqual(fixture.publishedStates, [.failed], label)
                    XCTAssertEqual(fixture.errorTexts, [
                        "Codex may have received this message.",
                        "Repo Prompt could not verify whether the Codex run is still active. Reconnect required."
                    ], label)
                    XCTAssertFalse(session.items.contains { $0.text.contains("confirmed that Codex completed") }, label)
                    XCTAssertEqual(session.codexConversationID, savedThreadID, label)
                    XCTAssertEqual(session.providerCleanupHandle, savedHandle, label)
                    XCTAssertEqual(session.pendingHandoff.payload, "carried-context", label)
                    XCTAssertFalse(session.pendingHandoff.isStagedForSend, label)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts.count), [1, 0], label)
                    guard ended else { return }

                    controllers.configure = { _ in }
                    let next = try fixture.submit("deliberate")
                    try await startupTestJoin(next.task)
                    XCTAssertEqual(next.phase, .accepted, label)
                    let receiver = try XCTUnwrap(controllers.controllers.last, label)
                    XCTAssertEqual(receiver.startOrResumeTargets.map { $0?.conversationID }, [savedThreadID], label)
                    let sent = try XCTUnwrap(receiver.startUserTurnTexts.last, label)
                    XCTAssertTrue(sent.contains("deliberate"), "\(label): \(sent)")
                    XCTAssertEqual(sent.components(separatedBy: "carried-context").count, 2, "\(label): \(sent)")
                    XCTAssertNil(session.pendingHandoff.payload, label)
                }
            }
        }

        /// A message that Codex accepted keeps its run when the thread read after a reconnect shows a running
        /// turn without naming it. When the read or an event names another turn, the run fails.
        func testAcceptedMessageGoesOnUnlessAReconnectShowsAnotherTurn() async throws {
            enum Finding: CaseIterable {
                case unnamedTurn
                case otherTurn
                case otherTurnCompletesDuringTheRead
            }
            for finding in Finding.allCases {
                let label = "\(finding)"
                try await withWatchdogFixture { fixture, controllers in
                    let session = fixture.session
                    let ticket = try fixture.submit("first")
                    try await startupTestJoin(ticket.task)
                    await fixture.handle(.turnStarted(turnID: "ours"))
                    let readHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(readHold)
                    controllers.configure = { controller in
                        controller.snapshotHold = readHold
                        controller.snapshotIsActiveWithoutTurnID = finding == .unnamedTurn
                        controller.snapshotActiveTurnID = finding == .otherTurn ? "other" : nil
                    }
                    try await startupTestLetWatchdogRecover(session)
                    try await startupTestEventually { readHold.isWaiting }
                    if finding == .otherTurnCompletesDuringTheRead {
                        try await fixture.completeActiveTurn(turnID: "other", on: controllers.controllers.last)
                    }
                    readHold.release()
                    let goesOn = finding == .unnamedTurn
                    try await startupTestEventually {
                        goesOn ? session.codexAnonymousActiveTurn != nil : !session.runState.isActive && !session.terminalCommitInProgress
                    }
                    XCTAssertEqual(controllers.controllers.count, 2, label)
                    XCTAssertEqual(session.activeRunOwnership, goesOn ? ticket.ownership : nil, label)
                    XCTAssertEqual(session.runState, goesOn ? .running : .failed, label)
                    XCTAssertEqual(fixture.publishedStates, goesOn ? [] : [.failed], label)
                }
            }
        }

        /// An archive takes its chats out of their tabs first, and then ends their runs one by one. A chat that
        /// waits for its turn there doesn't send its message again.
        func testArchivedChatDoesNotSendItsMessageAgain() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                authRecovery: CountingAuthRecovery()
            ) { fixture in
                let viewModel = fixture.viewModel
                let hookListHold = StartupTestHeldGate()
                let teardownHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(contentsOf: [hookListHold, teardownHold])
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                controllers.configure = { $0.hookListHold = hookListHold }
                let recovery = Task {
                    await viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        signInFailure,
                        session: fixture.session,
                        sourceController: fixture.controller
                    )
                }
                fixture.cleanup.join(recovery)
                try await startupTestEventually { hookListHold.isWaiting }

                // The archive goes by tab ID, so this chat's run ends first.
                let earlierTabID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
                viewModel.test_installLiveSession(startupTestCodexSession(tabID: earlierTabID))
                viewModel.test_setComposeTabRemovalTeardownObserver { tabID in
                    if tabID == earlierTabID {
                        await teardownHold.wait()
                    }
                }
                let archive = Task {
                    _ = await viewModel.handleComposeTabsDidRemove(
                        [earlierTabID, fixture.tabID],
                        reason: .stash,
                        workspaceID: UUID()
                    )
                }
                fixture.cleanup.join(archive)
                try await startupTestEventually { teardownHold.isWaiting }
                hookListHold.release()
                guard await startupTestJoinBounded(recovery, "the recovery didn't finish") else { return }
                teardownHold.release()
                guard await startupTestJoinBounded(archive, "the archive didn't finish") else { return }

                XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["first"], []])
                XCTAssertEqual(fixture.session.runState, .cancelled)
                XCTAssertEqual(fixture.publishedStates, [.cancelled])
            }
        }

        /// The message goes out again only in the conversation it was written for. A start that opened
        /// another one during the refresh ends the run with an error instead.
        func testSignInRecoveryDoesNotSendIntoAnotherConversation() async throws {
            let refreshGate = StartupTestHeldGate()
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [
                [.succeed(threadID: "original-thread")],
                [.succeed(threadID: "other-thread")]
            ]
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                authRecovery: CountingAuthRecovery(gate: refreshGate)
            ) { fixture in
                fixture.cleanup.heldGates.append(refreshGate)
                let session = fixture.session
                let coordinator = fixture.viewModel.test_codexCoordinator
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                let recovery = Task {
                    await coordinator.test_handleCodexNativeEvent(
                        signInFailure,
                        session: session,
                        sourceController: fixture.controller
                    )
                }
                fixture.cleanup.join(recovery)
                try await startupTestEventually { refreshGate.isWaiting }

                session.codexNeedsReconnect = true
                let reopening = Task { await coordinator.ensureCodexNativeSession(session: session) }
                fixture.cleanup.join(reopening)
                guard await startupTestJoinBounded(reopening, "the chat didn't reopen") else { return }
                XCTAssertEqual(session.codexConversationID, "other-thread")
                refreshGate.release()
                guard await startupTestJoinBounded(recovery, "the recovery didn't finish") else { return }

                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), ["first"])
                XCTAssertEqual(session.runState, .failed)
                XCTAssertEqual(fixture.errorTexts, [
                    "Codex authentication was refreshed, but the chat changed before the message was resent. Send it again."
                ])
            }
        }

        /// A message that was stopped stays stopped: when the sign-in expires during a later `/compact`,
        /// there is no message to send again, and the compaction fails.
        func testSignInFailureDuringACompactionDoesNotSendAStoppedMessage() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                authRecovery: CountingAuthRecovery()
            ) { fixture in
                let session = fixture.session
                let first = try fixture.submit("stopped")
                try await startupTestJoin(first.task)
                try await startupTestSettle(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand
                )
                try await startupTestEventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
                let compacting = try XCTUnwrap(controllers.controllers.last)
                try await startupTestSettle(on: fixture) {
                    await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        self.signInFailure,
                        session: session,
                        sourceController: compacting
                    )
                }
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), ["stopped"])
                XCTAssertEqual(session.runState, .failed)
                XCTAssertEqual(fixture.errorTexts, ["token refresh failed"])
            }
        }

        /// A first message that Codex refuses with a sign-in error goes out again after the refresh. It
        /// comes back to the message box if the refresh fails or Codex refuses it again. It stays in the chat
        /// if an event reported the error first and its run has failed by the time Codex refuses it. When the
        /// process exits instead of answering, Codex may have acted on the message, so it isn't sent again,
        /// whatever the process printed last.
        func testFirstMessageGoesOutAgainOnlyIfCodexRefusedIt() async throws {
            typealias ClientError = CodexAppServerClient.ClientError
            let exited = ClientError.processExited(.init(
                executablePath: "/usr/local/bin/codex",
                launchDirectory: "/tmp",
                pid: 4242,
                status: .exited(code: 1),
                stderrTail: Data("external auth is active".utf8),
                stderrWasTruncated: false,
                stderrWasSettled: true
            ))
            // Read from Codex's own answer, whose text names a timeout of its own.
            let refusedForATimeout = try ClientError.requestFailed(XCTUnwrap(CodexAppServerClient.requestFailure(
                method: "turn/start",
                errorObject: ["code": -32600, "message": "external auth is active, account lookup timed out after 5s"]
            )))
            // The client's own error when no answer came. Its text names the sign-in, so that only the missing
            // answer keeps the message from going out again.
            let noAnswer = ClientError.requestFailed(.init(
                method: "turn/start",
                code: nil,
                message: "Request timed out after 120.0s, external auth is active",
                data: nil
            ))
            let mayHaveArrived = "Codex may have received this message."
            let signIn = "Sign in to Codex again."
            let cases: [(label: String, error: ClientError, refresh: CodexManagedAuthRefreshResult, sent: [[String]], draft: String, shownError: String?)] = [
                ("refused", signInRefusal, .recovered(account: nil), [["first"], ["first"]], "", nil),
                ("refused for a timeout", refusedForATimeout, .recovered(account: nil), [["first"], ["first"]], "", nil),
                ("refused twice", signInRefusal, .recovered(account: nil), [["first"], ["first"]], "first", CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage),
                ("refused, sign-in needed", signInRefusal, .requiresUserLogin(message: signIn), [["first"]], "first", signIn),
                ("refused after its run failed", signInRefusal, .requiresUserLogin(message: signIn), [["first"]], "", signIn),
                ("process exited", exited, .recovered(account: nil), [["first"]], "", mayHaveArrived),
                ("no answer in time", noAnswer, .recovered(account: nil), [["first"]], "", mayHaveArrived)
            ]
            for (label, error, refresh, sent, draft, shownError) in cases {
                let controllers = StartupTestCodexControllerRecorder()
                try await withRoutingFixture(
                    routesOnPolicyInstall: true,
                    controllers: controllers,
                    authRecovery: CountingAuthRecovery(result: refresh)
                ) { fixture in
                    controllers.configure = { [first = fixture.controller] controller in
                        controller.startUserTurnError = controller === first || label == "refused twice" ? error : nil
                    }
                    let refusalHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(refusalHold)
                    let runFailsFirst = label == "refused after its run failed"
                    fixture.controller.startUserTurnHold = runFailsFirst ? refusalHold : nil
                    let first = try fixture.submit("first")
                    if runFailsFirst {
                        try await startupTestEventually { refusalHold.isWaiting }
                        await fixture.handle(signInFailure, from: fixture.controller)
                        refusalHold.release()
                    }
                    try await startupTestJoin(first.task)
                    XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), sent, label)
                    XCTAssertEqual(fixture.session.runState, shownError == nil ? .running : .failed, label)
                    XCTAssertEqual(fixture.session.draftText, draft, label)
                    XCTAssertEqual(fixture.errorTexts.contains { $0 == shownError }, shownError != nil, "\(label): \(fixture.errorTexts)")
                    XCTAssertEqual(fixture.errorTexts.contains(mayHaveArrived), shownError == mayHaveArrived, label)
                }
            }
        }

        /// Codex never got a message that it refused, so Stop during the refresh that follows returns it,
        /// and doesn't wait for the refresh, which can take minutes.
        func testStopDuringTheRefreshReturnsARefusedMessage() async throws {
            let refreshGate = StartupTestHeldGate()
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                authRecovery: CountingAuthRecovery(gate: refreshGate)
            ) { fixture in
                fixture.cleanup.heldGates.append(refreshGate)
                fixture.controller.startUserTurnError = signInRefusal
                let first = try fixture.submit("first")
                try await startupTestEventually { refreshGate.isWaiting }
                try await startupTestSettle(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                try await startupTestJoin(first.task)
                XCTAssertTrue(refreshGate.isWaiting)
                XCTAssertEqual(fixture.session.runState, .cancelled)
                XCTAssertEqual(fixture.session.draftText, "first")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, ["first"])
            }
        }

        /// Stop also ends a sign-in recovery that is reconnecting, so the next message isn't refused
        /// while the abandoned start waits for its route.
        func testStopDuringASignInReconnectLetsTheNextMessageOut() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(
                routesOnPolicyInstall: false,
                routingTimeoutMs: 60000,
                controllers: controllers,
                authRecovery: CountingAuthRecovery()
            ) { fixture in
                let events = AsyncStream<CodexNativeSessionController.Event>.makeStream()
                fixture.controller.liveEvents = events
                let first = try fixture.submit("first")
                try await MCPRoutingWaiter.notifyRouted(runID: awaitRoutingWait(fixture))
                try await startupTestJoin(first.task)

                events.continuation.yield(signInFailure)
                try await startupTestEventually { fixture.policies.runIDs.count == 2 }
                _ = try await awaitRoutingWait(fixture, runID: fixture.policies.runIDs[1])
                try await startupTestSettle(on: fixture) { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                XCTAssertEqual(fixture.session.runState, .cancelled)
                try await startupTestEventually {
                    !fixture.viewModel.test_codexCoordinator.test_hasCodexStartupClaim(for: fixture.session)
                }

                let second = try fixture.submit("second")
                try await startupTestEventually { fixture.policies.runIDs.count == 3 }
                try await MCPRoutingWaiter.notifyRouted(runID: awaitRoutingWait(fixture, runID: fixture.policies.runIDs[2]))
                try await startupTestJoin(second.task)
                XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["first"], [], ["second"]])
                XCTAssertEqual(fixture.session.runState, .running)
                XCTAssertEqual(fixture.errorTexts, [])
            }
        }

        /// After a successful refresh, a reconnect that times out reports the timeout instead of
        /// asking the user to sign in, and the turn that waited for the refresh isn't sent again.
        func testManagedAuthRecoveryReportsATimedOutReconnect() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [
                [],
                [.requestTimeout(method: "thread/resume")]
            ]
            let message = "auth retry turn"
            let expectedError = "Codex native resume failed: thread/resume: Request timed out after 120.0s. "
                + "No new thread was started, and the saved conversation is kept. "
                + "Try again, or use Handoff to New Chat on a message to continue in a new chat."

            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                authRecovery: CountingAuthRecovery()
            ) { fixture in
                let first = try fixture.submit(message)
                try await startupTestJoin(first.task)
                let threadID = try XCTUnwrap(fixture.session.codexConversationID)

                try await startupTestSettle(on: fixture) {
                    await fixture.viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                        self.signInFailure,
                        session: fixture.session,
                        sourceController: fixture.controller
                    )
                }

                XCTAssertEqual(
                    controllers.controllers.map { $0.startOrResumeTargets.map { $0?.conversationID } },
                    [[nil], [threadID]],
                    "the reconnect didn't resume the run's thread"
                )
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.failureReason, .resumeTimedOut)
                XCTAssertEqual(fixture.errorTexts, [expectedError])
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [message], "the turn was sent again")
                XCTAssertEqual(fixture.session.codexConversationID, threadID)
            }
        }

        /// When the watchdog reconnects a silent compaction and that resume times out, the run
        /// keeps its ID through the failed start, so the recovery ends it with the timeout, also when a
        /// Codex setting changes while the old process shuts down. The chat then takes the next message,
        /// which resumes the saved thread under a run of its own.
        func testTimedOutReconnectDuringACompactionEndsTheRun() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [
                [.succeed(threadID: savedThreadID, rolloutPath: savedRolloutPath)],
                [.requestTimeout(method: "thread/resume")],
                [.succeed(threadID: savedThreadID, rolloutPath: savedRolloutPath)]
            ]
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                stallWatchdogThreshold: 60
            ) { fixture in
                let session = fixture.session
                installSavedThread(on: session)
                XCTAssertEqual(
                    fixture.viewModel.submitUserTurn(text: "/compact", tabID: fixture.tabID),
                    .submittedControlPlaneCommand
                )
                try await startupTestEventually { session.items.contains { $0.text == "Requested Codex context compaction." } }
                let compactionRunID = try XCTUnwrap(session.runID)

                let shutdownHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(shutdownHold)
                controllers.shutdownHold = shutdownHold
                try await startupTestLetWatchdogRecover(session)
                try await startupTestEventually { shutdownHold.isWaiting }
                fixture.viewModel.test_codexCoordinator.handleToolPreferencesChanged(for: session)
                shutdownHold.release()
                let runEnded = await startupTestWaitBounded {
                    controllers.controllers.count == 2 && !session.runState.isActive && !session.terminalCommitInProgress
                }
                XCTAssertTrue(runEnded, "the run didn't end after the reconnect timed out")
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(fixture.errorTexts.count, 1, "\(fixture.errorTexts)")
                XCTAssertEqual(session.lastTerminalCommitRevision?.failureReason, .resumeTimedOut)
                XCTAssertNil(session.activeRunOwnership)

                let next = try fixture.submit("after the reconnect timed out")
                try await startupTestJoin(next.task)
                XCTAssertEqual(controllers.controllers.count, 3)
                let nextTarget = controllers.controllers.last?.startOrResumeTargets.first ?? nil
                XCTAssertEqual(nextTarget?.conversationID, savedThreadID)
                XCTAssertEqual(nextTarget?.rolloutPath, savedRolloutPath)
                XCTAssertEqual(controllers.controllers.last?.startUserTurnTexts, ["after the reconnect timed out"])
                let nextRunID = try XCTUnwrap(fixture.policies.runIDs.last)
                XCTAssertNotEqual(nextRunID, compactionRunID, "the next send reused the compaction's run ID")
                XCTAssertEqual(session.runID, nextRunID)
            }
        }

        /// A warm readiness check that resumes while a replacement start is still waiting for routing
        /// must not report the replacement controller as ready.
        func testWarmReadinessDoesNotAdoptReplacementWhileItsRouteIsPending() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [
                [.succeed(threadID: "initial-thread")],
                [.succeed(threadID: "replacement-thread")]
            ]
            try await withRoutingFixture(
                routesOnPolicyInstall: false,
                routingTimeoutMs: 60000,
                controllers: controllers
            ) { fixture in
                let initial = try fixture.submit("initial")
                let initialRunID = try await awaitRoutingWait(fixture)
                await MCPRoutingWaiter.notifyRouted(runID: initialRunID)
                try await startupTestJoin(initial.task)
                XCTAssertEqual(fixture.session.runState, .running)

                let readyGate = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(readyGate)
                let coordinator = fixture.viewModel.test_codexCoordinator
                coordinator.test_setReadySessionToolTrackingGate {
                    await readyGate.wait()
                }
                let warmReadiness = Task {
                    await coordinator.ensureCodexNativeSession(
                        session: fixture.session,
                        semanticRunState: .idle
                    )
                }
                fixture.cleanup.join(warmReadiness)
                try await startupTestEventually { readyGate.isWaiting }

                let replacement = Task {
                    await coordinator.ensureCodexNativeSession(session: fixture.session)
                }
                fixture.cleanup.join(replacement)
                try await startupTestEventually {
                    coordinator.test_hasPendingCodexStart(for: fixture.session)
                }
                let replacementRunID = try XCTUnwrap(fixture.policies.runIDs.last)
                _ = try await awaitRoutingWait(fixture, runID: replacementRunID)

                readyGate.release()
                guard await startupTestJoinBounded(
                    warmReadiness,
                    "the warm readiness check did not finish"
                ) else { return }
                let warmResult = await warmReadiness.value
                await MCPRoutingWaiter.notifyRouted(runID: replacementRunID)
                guard await startupTestJoinBounded(replacement, "the replacement did not finish") else { return }
                let replacementResult = await replacement.value

                if case .startupInProgress = warmResult {} else {
                    XCTFail("warm readiness adopted an unrouted replacement: \(warmResult)")
                }
                if case let .ready(ready) = replacementResult {
                    XCTAssertEqual(ready.threadID, "replacement-thread")
                    XCTAssertEqual(fixture.session.codexConversationID, "replacement-thread")
                } else {
                    XCTFail("the routed replacement did not become ready: \(replacementResult)")
                }
            }
        }

        /// A `.routed` signal is not enough to publish a start: a route the current controller's
        /// process does not own is revoked, and the start fails without replacing the saved thread.
        func testRoutedSignalWithoutCurrentControllerAuthorityCannotCommit() async throws {
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                routeOwnerValidator: { _, _, _, _ in false }
            ) { fixture in
                installSavedThread(on: fixture.session)
                let ticket = try fixture.submit("next")
                try await startupTestJoin(ticket.task)

                let runID = try XCTUnwrap(fixture.policies.runIDs.first)
                await assertSavedThreadKept(fixture)
                XCTAssertNil(fixture.session.codexController)
                XCTAssertFalse(fixture.session.codexNeedsReconnect)
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
                XCTAssertEqual(fixture.errorTexts, [routingUnavailableMessage])
                XCTAssertEqual(fixture.publishedStates, [.failed])
                try await assertNoBootstrapStateRemains(for: runID)
            }
        }

        /// A start whose run, attempt, or controller changed while it waited for routing publishes
        /// nothing, retires only the controller it started, and leaves a successor's alone.
        func testLateStartupCannotPublishOrRetireASuccessor() async throws {
            try await withStagedStart { fixture, controllers, start, runID in
                let label = "run replaced"
                fixture.session.installRunID(UUID())
                await MCPRoutingWaiter.notifyRouted(runID: runID)
                guard case .superseded = await start.value else {
                    return XCTFail("\(label): the start was not superseded")
                }
                await assertSavedThreadKept(fixture, label)
                XCTAssertEqual(freshThreadNoticeCount(fixture), 0, label)
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [], label)
            }

            try await withStagedStart { fixture, controllers, start, runID in
                let label = "same-run attempt drift"
                let coordinator = fixture.viewModel.test_codexCoordinator
                fixture.session.beginRunAttempt(source: "codex-routing-readiness-successor")
                XCTAssertEqual(fixture.session.runID, runID, label)
                await MCPRoutingWaiter.notifyRouted(runID: runID)
                guard case .superseded = await start.value else {
                    return XCTFail("\(label): the start was not superseded")
                }
                await assertSavedThreadKept(fixture, label)
                XCTAssertNil(fixture.session.codexController, "\(label): the unpublished controller was kept")
                XCTAssertFalse(fixture.session.codexNeedsReconnect, label)
                try await startupTestEventually { controllers.controllers[0].shutdownCount == 1 }

                fixture.session.runState = .idle
                fixture.session.beginRunAttempt(source: "codex-routing-readiness-later-send")
                let later = Task {
                    await coordinator.sendCodexNativeMessage(session: fixture.session, text: "later", attachments: [])
                }
                fixture.cleanup.join(later)
                try await startupTestEventually { controllers.controllers.count == 2 && coordinator.test_hasPendingCodexStart(for: fixture.session) }
                XCTAssertEqual(
                    controllers.controllers[1].startOrResumeTargets.map { $0?.conversationID },
                    [savedThreadID],
                    "\(label): the later send did not resume the saved thread"
                )
                try await MCPRoutingWaiter.notifyFailed(runID: XCTUnwrap(fixture.session.runID))
                guard await startupTestJoinBounded(later, "\(label): the later send did not finish") else { return }
                await assertSavedThreadKept(fixture, "\(label), after the later send")
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [], label)
            }

            try await withStagedStart { fixture, controllers, start, runID in
                let label = "successor controller installed"
                fixture.session.beginRunAttempt(source: "codex-routing-readiness-successor-controller")
                let successor = StartupTestCodexController(gatesStartup: false)
                fixture.session.codexController = successor
                await MCPRoutingWaiter.notifyRouted(runID: runID)
                guard case .superseded = await start.value else {
                    return XCTFail("\(label): the start was not superseded")
                }
                await assertSavedThreadKept(fixture, label)
                XCTAssertTrue(fixture.session.codexController === successor, "\(label): the successor was replaced")
                XCTAssertEqual(successor.shutdownCount, 0, "\(label): the successor was shut down")
                XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), [], label)
                fixture.session.codexController = nil
            }
        }

        /// Without managed tooling there is no lease and no routing wait; a native start failure
        /// still reports its own phase.
        func testUnmanagedToolingNativeStartFailureKeepsItsPhase() async throws {
            try await withRoutingFixture(routesOnPolicyInstall: false, shouldManageCodexTooling: false) { fixture in
                fixture.controller.startupError = NSError(
                    domain: "CodexMCPRoutingReadinessTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "app-server exited"]
                )

                let ticket = try fixture.submit("first")
                try await startupTestJoin(ticket.task)

                XCTAssertEqual(fixture.policies.runIDs, [], "unmanaged tooling installed a run policy")
                XCTAssertEqual(fixture.controller.startUserTurnTexts, [])
                XCTAssertEqual(fixture.errorTexts, ["Codex native start failed: app-server exited"])
                XCTAssertEqual(fixture.publishedStates, [.failed])
                XCTAssertEqual(fixture.session.runState, .failed)
            }
        }

        /// Codex's process can exit while the chat still prepares a follow-up, or while a new connection for it
        /// starts. The run fails at once, whether the event stream or the request reports the exit first. What
        /// was typed goes back once, in order and above newer typing, and the next message resumes the thread.
        func testProcessExitDuringFollowUpPreparationReturnsTheDraft() async throws {
            enum FirstSign: CaseIterable {
                case streamEndBeforeTheConnectionIsUsed
                case streamEndOfANewConnection
                case failedRequestOfANewConnection
            }
            for firstSign in FirstSign.allCases {
                let label = "\(firstSign)"
                let requestFailsFirst = firstSign == .failedRequestOfANewConnection
                let controllers = StartupTestCodexControllerRecorder()
                try await withRoutingFixture(routesOnPolicyInstall: true, controllers: controllers) { fixture in
                    let session = fixture.session
                    let registration = try await fixture.activateMCPControl(startPending: false)
                    fixture.controller.liveEvents = AsyncStream.makeStream()
                    let first = try fixture.submit("first")
                    try await startupTestJoin(first.task)
                    let owner = try XCTUnwrap(session.activeRunOwnership, label)
                    let startHold: StartupTestHeldGate
                    if firstSign == .streamEndBeforeTheConnectionIsUsed {
                        startHold = StartupTestHeldGate()
                        fixture.cleanup.heldGates.append(startHold)
                        fixture.viewModel.test_beforeStartMessageAugmentation = { [startHold] _ in await startHold.wait() }
                    } else {
                        startHold = fixture.holdNextConnection(
                            failingWith: requestFailsFirst ? startupTestProcessExit(lastOutput: "") : nil
                        )
                    }
                    // Only the chat on screen shows why a message came back.
                    fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                    let texts = ["second", "third"]
                    let images = texts.map { AgentImageAttachment(source: .url("https://example.invalid/\($0).png")) }
                    for (text, image) in zip(texts, images) {
                        session.pendingImageAttachments = [image]
                        XCTAssertEqual(fixture.viewModel.submitUserTurn(text: text, tabID: fixture.tabID), .submitted, label)
                    }
                    try await startupTestEventually { startHold.isWaiting }
                    fixture.viewModel.storeDraftText(for: fixture.tabID, "typed since")
                    let exited = try XCTUnwrap(controllers.controllers.last, label)

                    if requestFailsFirst {
                        startHold.release()
                    } else {
                        exited.loseTransport()
                    }
                    try await fixture.expectProcessExitResult(of: owner, registration: registration, label: label)
                    XCTAssertEqual(startHold.isWaiting, !requestFailsFirst, "\(label): the run waited for the request")
                    let revision = session.lastTerminalCommitRevision

                    // The second sign of the same exit.
                    if requestFailsFirst {
                        exited.loseTransport()
                    } else {
                        startHold.release()
                    }
                    try await startupTestEventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
                    XCTAssertEqual(session.lastTerminalCommitRevision, revision, label)
                    XCTAssertEqual(fixture.errorTexts, [startupTestProcessEndedMessage], label)
                    XCTAssertEqual(session.draftText, "second\nthird\ntyped since", label)
                    XCTAssertEqual(fixture.viewModel.draftRestorationEvent?.message, "", "\(label): a second notice")
                    XCTAssertEqual(session.pendingImageAttachments, images, label)
                    XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["first"], label)
                    XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), ["first"], label)

                    controllers.configure = { _ in }
                    fixture.viewModel.test_beforeStartMessageAugmentation = nil
                    let next = try fixture.submit("after the exit")
                    try await startupTestJoin(next.task)
                    XCTAssertEqual(controllers.controllers.flatMap(\.startUserTurnTexts), ["first", "after the exit"], label)
                    XCTAssertFalse(controllers.controllers.last === exited, label)
                    XCTAssertEqual(
                        controllers.controllers.last?.startOrResumeTargets.map { $0?.conversationID },
                        ["startup-ticket-test"],
                        label
                    )
                    XCTAssertEqual(fixture.publishedStates, [.failed], label)
                }
            }
        }

        /// An agent's follow-up stays out of the message box. The agent learns that it wasn't sent, and the chat
        /// keeps a copy above the run's error.
        func testProcessExitDuringAnAutomatedFollowUpTellsItsSender() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(routesOnPolicyInstall: true, controllers: controllers) { fixture in
                let session = fixture.session
                try await fixture.activateMCPControl(startPending: false)
                let first = try fixture.submit("first")
                try await startupTestJoin(first.task)
                let startHold = fixture.holdNextConnection()
                session.codexSteerAckTracker.test_setTerminalStateTimeoutSeconds(30)
                let steer = Task { @MainActor [viewModel = fixture.viewModel, sessionID = fixture.sessionID] in
                    do {
                        _ = try await viewModel.mcpDispatchInstruction(
                            sessionID: sessionID,
                            text: "automated",
                            allowStartingRun: false
                        )
                        return "sent"
                    } catch {
                        return "\(error)"
                    }
                }
                fixture.cleanup.join(steer)
                try await startupTestEventually { startHold.isWaiting }

                controllers.controllers.last?.loseTransport()
                try await startupTestJoin(steer)
                let answer = await steer.value
                XCTAssertTrue(answer.contains("Codex's process ended before this message was sent."), answer)
                startHold.release()
                try await startupTestEventually { !session.codexDispatchSerialGate.hasOutstandingTicket }
                XCTAssertEqual(session.draftText, "")
                XCTAssertEqual(
                    session.items.filter { $0.kind == .user || $0.kind == .error }.map(\.text),
                    ["first", "This message wasn't sent:\nautomated", startupTestProcessEndedMessage]
                )
                XCTAssertEqual(controllers.controllers.map(\.startUserTurnTexts), [["first"], []])
            }
        }

        /// Opening a running chat from a link can reconnect it. If Codex's process exits before the new
        /// connection is published, the run fails at once and keeps its thread, whatever the process wrote last
        /// and whatever the reconnect still waits for. The next message isn't turned away.
        func testProcessExitDuringJoinedRoutingCannotPublishTheReplacement() async throws {
            enum Exit: CaseIterable {
                case whileWaitingForTheLease
                case duringTheResume
                /// The closed connection refuses the resume before the event stream reports its end.
                case beforeTheResume
                case duringASignInRefresh
                case duringTheResumeAfterASignInRefresh
                case duringTheFreshStartAfterAMissingThread
                case whileWaitingForTheRoute
            }
            let misleadingExit = startupTestProcessExit(
                lastOutput: "failed to load rollout: no such file or directory; external auth is active"
            )
            for exit in Exit.allCases {
                let label = "\(exit)"
                // What the requests get in order, and how many each connection receives.
                let (requestErrors, expectedStarts): ([Error], [Int]) = switch exit {
                case .whileWaitingForTheLease: ([], [0])
                case .whileWaitingForTheRoute: ([], [1])
                case .duringTheResume: ([misleadingExit], [1])
                case .beforeTheResume: ([CodexSessionControllerError.invalidLifecycleState("terminated")], [1])
                case .duringASignInRefresh: ([signInRefusal], [1])
                case .duringTheResumeAfterASignInRefresh: ([signInRefusal, misleadingExit], [1, 1])
                case .duringTheFreshStartAfterAMissingThread: (
                        [CodexAppServerClient.ClientError.requestFailed(.init(
                            method: "thread/resume", code: -32600, message: "no rollout found for thread id \(savedThreadID)", data: nil
                        )), misleadingExit],
                        [2]
                    )
                }
                let controllers = StartupTestCodexControllerRecorder()
                let refreshHold = exit == .duringASignInRefresh ? StartupTestHeldGate() : nil
                let authRecovery = CountingAuthRecovery(gate: refreshHold)
                try await withRoutingFixture(
                    routesOnPolicyInstall: false,
                    routingTimeoutMs: 60000,
                    controllers: controllers,
                    authRecovery: authRecovery
                ) { fixture in
                    fixture.cleanup.heldGates += [refreshHold].compactMap(\.self)
                    let (owner, registration) = try await startRunOnSavedThread(fixture)
                    var startErrors = requestErrors
                    controllers.configure = { controller in
                        controller.liveEvents = AsyncStream.makeStream()
                        controller.startupHook = { [weak controller] _ in
                            guard !startErrors.isEmpty else { return }
                            if exit == .beforeTheResume {
                                controller?.loseTransport()
                            }
                            throw startErrors.removeFirst()
                        }
                    }
                    let otherStart = UUID()
                    if exit == .whileWaitingForTheLease {
                        let isFree = await HeadlessAgentConnectionGate.acquire(otherStart)
                        XCTAssertTrue(isFree, label)
                        fixture.cleanup.releases.append {
                            Task { await HeadlessAgentConnectionGate.completeConnection(otherStart) }
                        }
                    }
                    let reopening = reopenRunningChat(fixture)
                    try await startupTestEventually { controllers.controllers.count > 1 && controllers.controllers[1].hasListener }
                    switch exit {
                    case .whileWaitingForTheLease:
                        controllers.controllers.last?.loseTransport()
                    case .whileWaitingForTheRoute:
                        try await startupTestEventually { fixture.policies.runIDs.count > 1 }
                        _ = try await awaitRoutingWait(fixture, runID: fixture.policies.runIDs.last)
                        controllers.controllers.last?.loseTransport()
                    case .duringASignInRefresh:
                        try await startupTestEventually { refreshHold?.isWaiting == true }
                        controllers.controllers.last?.loseTransport()
                    default:
                        break
                    }
                    try await fixture.expectProcessExitResult(of: owner, registration: registration, label: label)
                    let revision = fixture.session.lastTerminalCommitRevision
                    if exit == .whileWaitingForTheLease {
                        await HeadlessAgentConnectionGate.completeConnection(otherStart)
                    }
                    try await startupTestJoin(reopening)
                    controllers.controllers.last?.loseTransport()
                    XCTAssertEqual(controllers.controllers.dropFirst().map(\.startOrResumeCount), expectedStarts, label)
                    XCTAssertEqual(
                        authRecovery.refreshCount,
                        exit == .duringASignInRefresh || exit == .duringTheResumeAfterASignInRefresh ? 1 : 0,
                        label
                    )
                    await assertSavedThreadKept(fixture, label)
                    let policyCount = fixture.policies.runIDs.count
                    try await assertNoBootstrapStateRemains(for: XCTUnwrap(fixture.policies.runIDs.last, label))

                    controllers.configure = { _ in }
                    let next = try fixture.submit("after the exit")
                    try await startupTestEventually { fixture.policies.runIDs.count > policyCount }
                    try await MCPRoutingWaiter.notifyRouted(
                        runID: awaitRoutingWait(fixture, runID: fixture.policies.runIDs.last)
                    )
                    try await startupTestJoin(next.task)
                    XCTAssertEqual(controllers.controllers.last?.startUserTurnTexts, ["after the exit"], label)
                    XCTAssertEqual(
                        controllers.controllers.last?.startOrResumeTargets.map { $0?.conversationID },
                        [savedThreadID],
                        label
                    )
                    XCTAssertEqual(fixture.session.lastTerminalCommitRevision, nil, label)
                    XCTAssertEqual(revision.map { [$0] }, fixture.publications.revisions, label)
                    XCTAssertEqual(fixture.errorTexts, [startupTestProcessEndedMessage], label)
                }
            }
        }

        /// A reconnect can fail although no process exited, for example because none could start. The chat shows
        /// that error, and the run stays open.
        func testJoinedReconnectFailureWithoutAnExitLeavesTheRunOpen() async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(
                routesOnPolicyInstall: false,
                routingTimeoutMs: 60000,
                controllers: controllers
            ) { fixture in
                let (owner, _) = try await startRunOnSavedThread(fixture)
                controllers.configure = { $0.startupError = CodexAppServerClient.ClientError.processNotRunning }
                try await startupTestJoin(reopenRunningChat(fixture))
                let error = CodexAppServerClient.ClientError.processNotRunning.localizedDescription
                XCTAssertEqual(fixture.errorTexts, ["Codex native resume failed: \(error)"])
                XCTAssertEqual(fixture.session.runState, .running)
                XCTAssertEqual(fixture.session.activeRunOwnership, owner)
                XCTAssertEqual(fixture.publishedStates, [])
            }
        }

        // MARK: - Harness

        /// Records the run of every connection policy the lease installs, so cleanup revokes only
        /// this test's policies.
        private final class PolicyInstallRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var installedRunIDs: [UUID] = []

            func record(_ runID: UUID) {
                lock.withLock { installedRunIDs.append(runID) }
            }

            var runIDs: [UUID] {
                lock.withLock { installedRunIDs }
            }
        }

        @MainActor
        private final class SavedSessionRecorder {
            var sessions: [AgentSession] = []
        }

        private final class CountingAuthRecovery: CodexManagedAuthRecovering, @unchecked Sendable {
            let gate: StartupTestHeldGate?
            private let result: CodexManagedAuthRefreshResult
            private let lock = NSLock()
            private var refreshes = 0

            @MainActor
            init(gate: StartupTestHeldGate? = nil, result: CodexManagedAuthRefreshResult = .recovered(account: nil)) {
                self.gate = gate
                self.result = result
            }

            var refreshCount: Int {
                lock.withLock { refreshes }
            }

            func refreshManagedAccount() async -> CodexManagedAuthRefreshResult {
                lock.withLock { refreshes += 1 }
                await gate?.wait()
                return result
            }

            func checkManagedAccount() async -> CodexManagedAuthRefreshResult {
                await refreshManagedAccount()
            }

            func managedAccountSnapshot() async -> CodexManagedAccount? {
                nil
            }

            func startManagedChatgptLogin(
                openURL _: @MainActor @escaping @Sendable (URL) -> Void
            ) async -> CodexManagedChatgptLoginResult {
                .failed(message: "unused")
            }

            func startManagedChatgptDeviceCodeLogin(
                presentDeviceCode _: @MainActor @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) -> Void
            ) async -> CodexManagedChatgptLoginResult {
                .failed(message: "unused")
            }

            func logoutManagedAccount() async -> CodexManagedAuthLogoutResult {
                .signedOut
            }
        }

        @MainActor
        private final class RoutingFixture: StartupTestSessionFixture {
            let policies: PolicyInstallRecorder
            let saves: SavedSessionRecorder
            let recorder: StartupTestCodexControllerRecorder?
            let publications = StartupTestPublicationRecorder()

            var publishedStates: [AgentSessionRunState] {
                publications.revisions.map(\.terminalState)
            }

            /// Hands the coordinator an event of `source`, or of the latest controller without one.
            func handle(_ event: CodexNativeSessionController.Event, from source: StartupTestCodexController? = nil) async {
                await viewModel.test_codexCoordinator.test_handleCodexNativeEvent(
                    event, session: session, sourceController: source ?? recorder?.controllers.last ?? controller
                )
            }

            /// Sends a message in a chat with history whose request stays open until the returned gate opens.
            /// `reportedTurnID` names its turn in an event first. The request then fails, as when its
            /// connection closed, or gets its reply.
            func holdUnansweredStart(
                reportedTurnID: String? = nil,
                fails: Bool = true
            ) async throws -> (AgentRunStartupTicket, StartupTestHeldGate) {
                startupTestInstallSavedCodexHistory(on: session, conversationID: "startup-ticket-test", rolloutPath: nil)
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                controller.startUserTurnHold = hold
                controller.startUserTurnError = fails ? CodexAppServerClient.ClientError.processNotRunning : nil
                let ticket = try submit("next")
                try await startupTestEventually { hold.isWaiting }
                if let reportedTurnID {
                    await handle(.turnStarted(turnID: reportedTurnID), from: controller)
                }
                return (ticket, hold)
            }

            /// Makes the run's next command prepare a new connection. Its start waits for the returned gate and
            /// then fails with `error`, if there is one.
            func holdNextConnection(failingWith error: Error? = nil) -> StartupTestHeldGate {
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                recorder?.configure = { controller in
                    controller.liveEvents = AsyncStream.makeStream()
                    controller.startupHook = { _ in await hold.wait() }
                    controller.startupError = error
                }
                session.codexControllerFeatureState = nil
                return hold
            }

            /// Waits until the run of `owner` ended, and expects the one result of an exited process, which the
            /// agent that waits for the run also reads.
            func expectProcessExitResult(
                of owner: AgentRunOwnership,
                registration: AgentRunSessionStore.Registration,
                label: String,
                file: StaticString = #filePath,
                line: UInt = #line
            ) async throws {
                let ended = await startupTestWaitBounded { [session] in
                    !session.runState.isActive && !session.terminalCommitInProgress
                }
                XCTAssertTrue(ended, "\(label): the run went on without its process", file: file, line: line)
                let revision = session.lastTerminalCommitRevision
                XCTAssertEqual(revision?.ownership, owner, label, file: file, line: line)
                XCTAssertEqual(revision?.failureReason, .processCrash, label, file: file, line: line)
                XCTAssertEqual(publishedStates, [.failed], label, file: file, line: line)
                XCTAssertEqual(errorTexts, [startupTestProcessEndedMessage], label, file: file, line: line)
                let stored = await AgentRunSessionStore.snapshot(for: registration)
                XCTAssertEqual(stored?.status, .failed, label, file: file, line: line)
                XCTAssertEqual(stored?.failureReason, .processCrash, label, file: file, line: line)
            }

            /// Stops the run of an unanswered message while `boundary` holds up the reconnect, and expects the
            /// send to end as cancelled once. `boundary` stays closed.
            func stopDuringReconnect(
                _ ticket: AgentRunStartupTicket,
                request: StartupTestHeldGate,
                boundary: StartupTestHeldGate,
                label: String = "",
                file: StaticString = #filePath,
                line: UInt = #line
            ) async throws {
                try await startupTestLetWatchdogRecover(session)
                try await startupTestEventually(file: file, line: line) { boundary.isWaiting }
                request.release()
                try await startupTestEventually(file: file, line: line) { controller.failedStartUserTurnCount == 1 }

                try await startupTestSettle(on: self, file: file, line: line) { [viewModel, tabID] in
                    await viewModel.cancelAgentRun(tabID: tabID)
                }
                try await startupTestJoin(ticket.task, file: file, line: line)
                XCTAssertEqual(ticket.phase, .cancelled, label, file: file, line: line)
                XCTAssertFalse(session.codexDispatchSerialGate.hasOutstandingTicket, label, file: file, line: line)
                XCTAssertEqual(publishedStates, [.cancelled], label, file: file, line: line)
            }

            init(
                viewModel: AgentModeViewModel,
                session: AgentModeViewModel.TabSession,
                readiness: StartupTestGatedReadiness,
                controller: StartupTestCodexController,
                policies: PolicyInstallRecorder,
                saves: SavedSessionRecorder,
                recorder: StartupTestCodexControllerRecorder?
            ) {
                self.policies = policies
                self.saves = saves
                self.recorder = recorder
                super.init(viewModel: viewModel, session: session, readiness: readiness, controller: controller)
                publications.install(on: viewModel)
            }
        }

        /// Runs `body` against a fresh fixture and tears it down, all inside the shared-MCP lease.
        /// The fixture keeps the hosting view model alive for the whole test, since the lease reaches
        /// readiness through a weak reference to it.
        private func withRoutingFixture(
            routesOnPolicyInstall: Bool,
            routingTimeoutMs: Int = 300,
            shouldManageCodexTooling: Bool = true,
            controllers: StartupTestCodexControllerRecorder? = nil,
            authRecovery: (any CodexManagedAuthRecovering)? = nil,
            stallWatchdogThreshold: TimeInterval? = nil,
            routeOwnerValidator: @escaping CodexAgentModeCoordinator.CodexRouteOwnerValidator = { _, _, _, _ in true },
            _ body: @MainActor (RoutingFixture) async throws -> Void
        ) async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                let fixture = makeFixture(
                    routesOnPolicyInstall: routesOnPolicyInstall,
                    routingTimeoutMs: routingTimeoutMs,
                    shouldManageCodexTooling: shouldManageCodexTooling,
                    controllers: controllers,
                    authRecovery: authRecovery,
                    stallWatchdogThreshold: stallWatchdogThreshold,
                    routeOwnerValidator: routeOwnerValidator
                )
                var bodyError: Error?
                do {
                    try await body(fixture)
                } catch {
                    bodyError = error
                }
                await fixture.tearDown()
                for runID in fixture.policies.runIDs {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: codexClientName,
                        windowID: testWindowID,
                        runID: runID
                    )
                    await MCPRoutingWaiter.cleanup(runID: runID)
                }
                if let bodyError {
                    throw bodyError
                }
            }
        }

        /// A routed fixture whose watchdog acts only when a test makes the run look stalled.
        private func withWatchdogFixture(
            authRecovery: (any CodexManagedAuthRecovering)? = nil,
            _ body: @MainActor (RoutingFixture, StartupTestCodexControllerRecorder) async throws -> Void
        ) async throws {
            let controllers = StartupTestCodexControllerRecorder()
            try await withRoutingFixture(
                routesOnPolicyInstall: true,
                controllers: controllers,
                authRecovery: authRecovery,
                stallWatchdogThreshold: 60
            ) { fixture in
                try await body(fixture, controllers)
            }
        }

        private func makeFixture(
            routesOnPolicyInstall: Bool,
            routingTimeoutMs: Int,
            shouldManageCodexTooling: Bool,
            controllers: StartupTestCodexControllerRecorder?,
            authRecovery: (any CodexManagedAuthRecovering)?,
            stallWatchdogThreshold: TimeInterval?,
            routeOwnerValidator: @escaping CodexAgentModeCoordinator.CodexRouteOwnerValidator
        ) -> RoutingFixture {
            // A chat can save after the test ended and cleared the property.
            let storageRoot: URL = storageRoot
            let readiness = StartupTestGatedReadiness(gatedCalls: [])
            let controller = StartupTestCodexController(gatesStartup: false)
            let policies = PolicyInstallRecorder()
            let saves = SavedSessionRecorder()
            func makeController(runID: UUID) -> StartupTestCodexController {
                guard let controllers else { return controller }
                return controllers.makeController(
                    runID: runID,
                    using: controllers.controllers.isEmpty ? controller : nil
                )
            }
            // The real per-run policy lets the expected-PID policy arm. The routing waiter is
            // registered before the policy is installed, so signalling here resolves the later
            // routing wait as a routed child connection would.
            let policyInstaller: AgentModeViewModel.ConnectionPolicyInstaller = { clientName, windowID, restrictedTools, oneShot, reason, ttl, tabID, runID, additionalTools, purpose, taskLabelKind, allowsAgentExternalControlTools, requiresExpectedAgentPID in
                if let runID {
                    policies.record(runID)
                }
                await ServerNetworkManager.shared.installClientConnectionPolicy(
                    for: clientName,
                    windowID: windowID,
                    restrictedTools: restrictedTools,
                    oneShot: oneShot,
                    reason: reason,
                    ttl: ttl,
                    tabID: tabID,
                    runID: runID,
                    additionalTools: additionalTools,
                    purpose: purpose,
                    taskLabelKind: taskLabelKind,
                    allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                    requiresExpectedAgentPID: requiresExpectedAgentPID
                )
                if routesOnPolicyInstall, let runID {
                    await MCPRoutingWaiter.notifyRouted(runID: runID)
                }
            }
            let viewModel = AgentModeViewModel(
                testWindowID: testWindowID,
                testWorkspacePath: storageRoot.path,
                testWorkspaceDirectory: storageRoot,
                shouldManageCodexTooling: shouldManageCodexTooling,
                codexControllerFactory: { runID, _, _, _, _, _ in makeController(runID: runID) },
                codexControllerFactoryWithComputerUse: { runID, _, _, _, _, _, _, _ in makeController(runID: runID) },
                connectionPolicyInstaller: policyInstaller,
                mcpServerReadinessRequirement: { try await readiness.require() },
                testCodexManagedAuthRecovery: authRecovery,
                testCodexLeaseRoutingTimeoutMs: routingTimeoutMs,
                testCodexRouteOwnerValidator: routeOwnerValidator,
                testCodexStallWatchdogPollIntervalNanos: 10_000_000,
                testCodexStallWatchdogProbeThreshold: stallWatchdogThreshold,
                testCodexStallWatchdogRecoveryThreshold: stallWatchdogThreshold
            )
            let fixture = RoutingFixture(
                viewModel: viewModel,
                session: startupTestCodexSession(),
                readiness: readiness,
                controller: controller,
                policies: policies,
                saves: saves,
                recorder: controllers
            )
            viewModel.test_setPersistenceWorkspace(WorkspaceModel(name: "Codex routing readiness", repoPaths: []))
            viewModel.test_setAgentSessionSaver { agentSession, _, _ in
                saves.sessions.append(agentSession)
                return storageRoot.appendingPathComponent("\(agentSession.id.uuidString).json")
            }
            return fixture
        }

        private func installSavedThread(on session: AgentModeViewModel.TabSession) {
            startupTestInstallSavedCodexHistory(
                on: session,
                conversationID: savedThreadID,
                rolloutPath: savedRolloutPath
            )
            session.providerCleanupHandle = ProviderConversationCleanupHandle(
                provider: AgentProviderKind.codexExec.rawValue,
                conversationID: savedThreadID,
                rolloutPath: savedRolloutPath
            )
        }

        private func assertSavedThreadKept(
            _ fixture: RoutingFixture,
            _ label: String = "saved thread"
        ) async {
            let expectedHandle = ProviderConversationCleanupHandle(
                provider: AgentProviderKind.codexExec.rawValue,
                conversationID: savedThreadID,
                rolloutPath: savedRolloutPath
            )
            XCTAssertEqual(fixture.session.codexConversationID, savedThreadID, "\(label): thread ID changed")
            XCTAssertEqual(fixture.session.codexRolloutPath, savedRolloutPath, "\(label): rollout path changed")
            XCTAssertEqual(fixture.session.providerCleanupHandle, expectedHandle, "\(label): cleanup handle changed")

            fixture.session.isDirty = true
            fixture.viewModel.scheduleSave(for: fixture.session)
            await fixture.viewModel.flushSave(for: fixture.tabID)
            XCTAssertFalse(fixture.saves.sessions.isEmpty, "\(label): no persisted session snapshot was captured")
            for savedSession in fixture.saves.sessions {
                XCTAssertEqual(savedSession.codexConversationID, savedThreadID, "\(label): a save published a new thread ID")
                XCTAssertEqual(savedSession.codexRolloutPath, savedRolloutPath, "\(label): a save published a new rollout path")
                XCTAssertEqual(savedSession.providerCleanupHandle, expectedHandle, "\(label): a save published a new cleanup handle")
            }
        }

        private func assertSavedThreadPublished(
            _ fixture: RoutingFixture,
            threadID: String
        ) async {
            fixture.session.isDirty = true
            fixture.viewModel.scheduleSave(for: fixture.session)
            await fixture.viewModel.flushSave(for: fixture.tabID)
            let savedSession = fixture.saves.sessions.last
            XCTAssertEqual(savedSession?.codexConversationID, threadID)
            XCTAssertNil(savedSession?.codexRolloutPath)
            XCTAssertEqual(savedSession?.providerCleanupHandle?.conversationID, threadID)
            XCTAssertNil(savedSession?.providerCleanupHandle?.rolloutPath)
        }

        private func freshThreadNoticeCount(_ fixture: RoutingFixture) -> Int {
            fixture.session.items.filter {
                $0.kind == .system && $0.text.contains("Started a fresh thread.")
            }.count
        }

        private func withStagedStart(
            _ body: @MainActor (
                RoutingFixture,
                StartupTestCodexControllerRecorder,
                Task<CodexAgentModeCoordinator.CodexNativeReadinessOutcome, Never>,
                UUID
            ) async throws -> Void
        ) async throws {
            let controllers = StartupTestCodexControllerRecorder()
            controllers.scriptedStartsByController = [[.succeed(threadID: "staged-thread")]]
            try await withRoutingFixture(
                routesOnPolicyInstall: false,
                routingTimeoutMs: 60000,
                controllers: controllers
            ) { fixture in
                installSavedThread(on: fixture.session)
                fixture.session.runState = .running
                fixture.session.beginRunAttempt(source: "codex-routing-readiness-staged-start")
                let coordinator = fixture.viewModel.test_codexCoordinator
                let start = Task {
                    await coordinator.ensureCodexNativeSession(session: fixture.session)
                }
                fixture.cleanup.join(start)
                try await startupTestEventually { coordinator.test_hasPendingCodexStart(for: fixture.session) }
                let runID = try await awaitRoutingWait(fixture)
                try await body(fixture, controllers, start, runID)
            }
        }

        /// Starts a run that another agent waits for, on the thread that `assertSavedThreadKept` expects.
        private func startRunOnSavedThread(
            _ fixture: RoutingFixture
        ) async throws -> (AgentRunOwnership, AgentRunSessionStore.Registration) {
            installSavedThread(on: fixture.session)
            fixture.controller.scriptedStarts = [.succeed(threadID: savedThreadID, rolloutPath: savedRolloutPath)]
            let registration = try await fixture.activateMCPControl(startPending: false)
            let first = try fixture.submit("first")
            try await MCPRoutingWaiter.notifyRouted(runID: awaitRoutingWait(fixture))
            try await startupTestJoin(first.task)
            return try (XCTUnwrap(fixture.session.activeRunOwnership), registration)
        }

        /// Opens a chat whose run has to reconnect, as a link to the chat does.
        private func reopenRunningChat(_ fixture: RoutingFixture) -> Task<Void, Never> {
            fixture.session.codexNeedsReconnect = true
            let reopening = Task { [viewModel = fixture.viewModel, tabID = fixture.tabID] in
                _ = await viewModel.ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
            }
            fixture.cleanup.join(reopening)
            return reopening
        }

        /// Waits until the start's routing wait is suspended on its routing waiter and returns the
        /// start's run.
        private func awaitRoutingWait(
            _ fixture: RoutingFixture,
            runID expectedRunID: UUID? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> UUID {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let runID = expectedRunID ?? fixture.policies.runIDs.first,
                   await MCPRoutingWaiter.debugContinuationCount(runID: runID) >= 1
                {
                    return runID
                }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTFail("the start never suspended on its routing wait", file: file, line: line)
            throw StartupTestJoinTimeout()
        }

        private func assertNoBootstrapStateRemains(
            for runID: UUID,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let activeGate = await HeadlessAgentConnectionGate.shared.debugActiveConnectionID()
            XCTAssertNil(activeGate, "the bootstrap gate is still owned", file: file, line: line)
            let gateWaiters = await HeadlessAgentConnectionGate.shared.debugWaitingCount()
            XCTAssertEqual(gateWaiters, 0, "bootstrap gate waiters remain", file: file, line: line)
            let routingWaiters = await MCPRoutingWaiter.debugContinuationCount(runID: runID)
            XCTAssertEqual(routingWaiters, 0, "routing waiters remain for the run", file: file, line: line)
            let pendingPolicies = await ServerNetworkManager.shared.debugPendingPolicySnapshot(for: codexClientName)
            XCTAssertFalse(
                pendingPolicies.contains { $0.runID == runID },
                "the run's one-shot connection policy is still pending",
                file: file,
                line: line
            )
        }
    }

    private func snapshot(
        threadID: String = "startup-ticket-test",
        isActive: Bool = true,
        activeTurnIDs: [String] = ["live"],
        hasCompleteTurnMetadata: Bool = true
    ) -> CodexNativeSessionController.ThreadSnapshot {
        .init(
            conversationID: threadID,
            rolloutPath: nil,
            model: nil,
            reasoningEffort: nil,
            runtimeStatus: isActive ? .active(activeFlags: []) : .idle,
            currentTurnID: activeTurnIDs.last,
            activeTurnIDs: activeTurnIDs,
            hasCompleteTurnMetadata: hasCompleteTurnMetadata,
            latestTurnStatus: nil
        )
    }
#endif
