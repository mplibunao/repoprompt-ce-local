import Combine
import Foundation
@testable import RepoPromptApp
import XCTest

#if DEBUG
    /// Drives turns Claude Code starts by itself through the real view model, run service, terminal
    /// barrier, and coordinator. The Claude process is a recording fake that emits only the events a
    /// test sends it.
    @MainActor
    final class ClaudeProviderStartedTurnTests: XCTestCase {
        private var storageRoot: URL!

        override func setUp() async throws {
            try await super.setUp()
            storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClaudeProviderStartedTurnTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        }

        override func tearDown() async throws {
            if let storageRoot {
                try? FileManager.default.removeItem(at: storageRoot)
            }
            storageRoot = nil
            try await super.tearDown()
        }

        func testFollowUpOnTheSameProcessPublishesWithoutAnotherRoutingSignal() async throws {
            try await checkFollowUp(changingPermission: false, expectsRoutingWait: false)
        }

        func testFollowUpAfterAnIdlePermissionChangeWaitsForTheNewProcessToRoute() async throws {
            try await checkFollowUp(changingPermission: true, expectsRoutingWait: true)
        }

        private func checkFollowUp(changingPermission: Bool, expectsRoutingWait: Bool) async throws {
            let fixture = makeFixture()
            fixture.setPermission(.fullAccess)
            try await fixture.runHostTurn("first", answer: "first answer")
            let runID = try XCTUnwrap(fixture.session.runID)
            let tabID = fixture.tabID
            let firstRuntime = try fixture.runtime()

            // The old route can still be visible when a replacement starts with the same run ID.
            fixture.coordinator.test_runRouteIsCommitted = { $0 == runID && $1 == tabID }
            if changingPermission {
                fixture.setPermission(.requireApproval)
            }

            let turnID = try await fixture.sendHostTurn("second", routed: false)
            let runtime = try fixture.runtime()
            XCTAssertEqual(runtime !== firstRuntime, changingPermission)
            XCTAssertEqual(fixture.session.runID, runID)

            try await fixture.awaitNextPublication {
                await fixture.answer(turnID, with: "second answer", on: runtime)
                let reachedWaitOrCompletion = await MCPWindowTestSupport.waitUntil {
                    if !fixture.session.runState.isActive {
                        return true
                    }
                    return await MCPRoutingWaiter.debugContinuationCount(runID: runID) == 1
                }
                XCTAssertTrue(reachedWaitOrCompletion)

                let waiting = await MCPRoutingWaiter.debugContinuationCount(runID: runID) == 1
                XCTAssertEqual(waiting, expectsRoutingWait)
                if waiting {
                    XCTAssertEqual(fixture.assistantTexts, ["first answer"])
                    await MCPRoutingWaiter.notifyRouted(runID: runID)
                }
            }
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "second answer"])
        }

        /// Each turn Claude Code starts while the session is idle becomes its own attempt on the
        /// process run, under a related follow-up epoch, and publishes once. Nothing is sent and no
        /// user row is added.
        func testIdleProviderTurnsBecomeSeparateAttemptsThatPublishOnce() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.activateMCPControl()
            try await fixture.runHostTurn("host message", answer: "host answer")
            let processRunID = try XCTUnwrap(fixture.session.runID)
            let userRowIDs = fixture.userRowIDs

            try await fixture.runProviderTurn(events: [Self.content("first wake-up")])
            try await fixture.runProviderTurn(events: [Self.content("second wake-up")])

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .completed, .completed])
            XCTAssertEqual(Set(publications.revisions.map(\.ownership.attemptID)).count, 3)
            let providerRevisions = Array(publications.revisions.dropFirst())
            XCTAssertEqual(providerRevisions.map(\.expectedRunID), [processRunID, processRunID])
            XCTAssertEqual(providerRevisions.map(\.ownership.turnEpoch?.transitionKind), [.relatedFollowUp, .relatedFollowUp])
            let ordinals = publications.revisions.compactMap(\.ownership.turnEpoch?.ordinal)
            XCTAssertEqual(ordinals, ordinals.sorted())
            XCTAssertEqual(Set(ordinals).count, 3, "\(ordinals)")
            XCTAssertEqual(fixture.session.runID, processRunID)
            XCTAssertEqual(fixture.userRowIDs, userRowIDs)
            XCTAssertEqual(fixture.claude.runtimesCreated, 1)
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .assistant }.map(\.text),
                ["host answer", "first wake-up", "second wake-up"]
            )
        }

        /// A turn Claude Code started by itself whose only output is its final reply gets a new
        /// assistant row; the previous run's answer keeps its text and identity.
        func testFinalOnlyProviderReplyAddsARowInsteadOfReplacingThePreviousAnswer() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("host message", answer: "host answer")
            let hostAnswer = try XCTUnwrap(fixture.session.items.last { $0.kind == .assistant })

            try await fixture.runProviderTurn(events: [
                .stream(AIStreamResult(type: "final_content", text: "wake-up answer"))
            ])

            let assistantRows = fixture.session.items.filter { $0.kind == .assistant }
            XCTAssertEqual(assistantRows.map(\.text), ["host answer", "wake-up answer"])
            XCTAssertEqual(assistantRows.first?.id, hostAnswer.id)
        }

        /// The tool calls and usage of a turn Claude Code started by itself are recorded for its
        /// own attempt, which has no user input, and a queued submission keeps its estimate.
        func testProviderTurnToolsAndUsageBelongToItsAttempt() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("host message", answer: "host answer")
            let hostAnswer = try XCTUnwrap(fixture.session.items.last { $0.kind == .assistant })
            let queuedSubmissionID = UUID()
            fixture.session.pendingNonCodexUserInputTokenQueue.append(.init(submissionID: queuedSubmissionID, tokens: 42))
            let usageRowsBefore = fixture.session.providerTokenUsageByTurn.count
            let invocationID = UUID()

            try await fixture.runProviderTurn(events: [
                .stream(AIStreamResult(
                    type: "tool_call",
                    text: nil,
                    toolName: "Bash",
                    toolInvocationID: invocationID,
                    toolArgsJSON: #"{"command":"cat build.log"}"#
                )),
                .stream(AIStreamResult(
                    type: "tool_result",
                    text: nil,
                    toolName: "Bash",
                    toolInvocationID: invocationID,
                    toolResultJSON: #"{"stdout":"build finished without errors"}"#
                )),
                .stream(AIStreamResult(type: "usage", text: nil, contextUsedTokens: 1234))
            ])

            let toolRow = try XCTUnwrap(fixture.session.items.last { $0.toolInvocationID == invocationID })
            XCTAssertEqual(toolRow.kind, .toolResult)
            XCTAssertGreaterThan(toolRow.sequenceIndex, hostAnswer.sequenceIndex)
            XCTAssertEqual(fixture.session.providerTokenUsageByTurn.count, usageRowsBefore + 1)
            let usage = try XCTUnwrap(fixture.session.providerTokenUsageByTurn.last)
            XCTAssertEqual(usage.estimatedUserInputTokens, 0)
            XCTAssertGreaterThan(usage.estimatedToolInputTokens, 0)
            XCTAssertGreaterThan(usage.estimatedToolOutputTokens, 0)
            XCTAssertEqual(usage.contextUsedTokens, 1234)
            XCTAssertEqual(fixture.session.pendingNonCodexUserInputTokenQueue.map(\.submissionID), [queuedSubmissionID])
        }

        // MARK: - Sends and steering

        /// A turn Claude Code started while a host input was being written reaches the attempt
        /// before that input's registration, so it precedes the input: its failure isn't the run's
        /// outcome, and the input's final-only reply doesn't replace the turn's output.
        func testProviderTurnStartedDuringAHostSendPrecedesThatInput() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("first message", answer: "first answer")
            let wakeUp = UUID()
            fixture.claude.eventsDuringNextSend = [.providerTurnStarted(turnID: wakeUp), Self.content("wake-up output")]
            let hostTurn = try await fixture.sendHostTurn("second message")
            let runtime = try fixture.runtime()

            try await fixture.awaitNextPublication {
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .failed))
                await fixture.answer(hostTurn, with: "second answer", on: runtime)
            }

            XCTAssertEqual(fixture.assistantTexts, ["first answer", "wake-up output", "second answer"])
        }

        /// A message sent while a provider turn waits for adoption, before the adoption takes
        /// admission, starts a run that takes the turn as its predecessor: no separate attempt is
        /// adopted, and the turn's completion doesn't end the run.
        func testMessageSentBeforeTheAdoptionTakesAdmissionTakesTheProviderTurn() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            let first = try await fixture.sendHostTurn("first message")
            let publicationHold = try await fixture.answerHoldingPublication(first, with: "first answer", publications: publications)
            let wakeUp = try await fixture.startProviderTurn(events: [Self.content("wake-up output")])

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "second message", tabID: fixture.tabID), .submitted)
            let ticket = try XCTUnwrap(fixture.session.unresolvedStartupTicket)
            fixture.cleanup.tickets.append(ticket)
            publicationHold.release()
            try await startupTestJoin(ticket.task)
            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            let second = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
            let runtime = try fixture.runtime()

            try await fixture.awaitNextPublication {
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
                await fixture.answer(second, with: "second answer", on: runtime)
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .completed])
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "wake-up output", "second answer"])
        }

        /// Once the adoption holds its startup ticket, a message gets the startup refusal instead
        /// of starting a run beside it, and the adoption goes on.
        func testMessageSentWhileTheAdoptionHoldsItsTicketIsRefused() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("first message", answer: "first answer")
            let adoptionHold = fixture.holdAdoptionAfterEpochPreparation()
            let wakeUp = try await fixture.startProviderTurn()
            try await startupTestEventually { adoptionHold.isWaiting }
            let userRows = fixture.userRowIDs

            XCTAssertEqual(
                fixture.viewModel.submitUserTurn(text: "second message", tabID: fixture.tabID),
                .blocked(message: AgentModeViewModel.manualSubmissionDuringStartupMessage)
            )
            XCTAssertEqual(fixture.userRowIDs, userRows)

            adoptionHold.release()
            let runtime = try fixture.runtime()
            try await fixture.awaitNextPublication {
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
            }
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
        }

        /// A steer into a provider turn whose approval arrived before the interrupt cancels that
        /// approval first: Claude Code gets a cancel decision before the interrupt, and the session
        /// stops showing the request.
        func testSteerCancelsAPendingApprovalBeforeItInterrupts() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .interruptOnly
            try await fixture.runHostTurn("first message", answer: "first answer")
            let runtime = try fixture.runtime()
            await runtime.emit(.providerTurnStarted(turnID: UUID()))
            try await startupTestEventually { fixture.session.runState == .running }
            let turnInFlightHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(turnInFlightHold)
            fixture.claude.turnInFlightHold = turnInFlightHold
            fixture.claude.reportsTurnInFlight = true

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { turnInFlightHold.isWaiting }
            await runtime.emit(.approvalRequest(startupTestClaudeApprovalRequest(id: "wake-up-permission")))
            try await startupTestEventually { fixture.session.runState == .waitingForApproval }
            turnInFlightHold.release()

            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertEqual(fixture.claude.controls, [
                .permissionAnswered(requestID: "wake-up-permission", decision: .cancel),
                .interrupt
            ])
            XCTAssertNil(fixture.session.pendingApproval)
            XCTAssertEqual(fixture.session.runState, .running)
        }

        /// A steer sent while the first message is still being written waits until Claude Code has
        /// registered that message, so nothing is interrupted or written for the steer before then.
        /// On a process that takes a steer only by interrupting, Claude Code then stops the first
        /// message before its prompt check and reports that as an error, which the chat shows. The run
        /// completes on the steer's answer, and its result doesn't mention the error.
        func testEarlySteerSurvivesTheFirstMessageItInterrupts() async throws {
            let fixture = makeFixture()
            let registration = try await fixture.activateMCPControl()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .interruptOnly
            let sendHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(sendHold)
            fixture.claude.sendHold = sendHold
            let start = try fixture.submit("first message")
            try await startupTestJoin(start.task)
            try await startupTestEventually { sendHold.isWaiting }
            // The first message's own send has passed its check for a turn to interrupt.
            fixture.claude.reportsTurnInFlight = true

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { fixture.session.claudeSteeringFlush != nil }
            let steerMovedEarly = await startupTestWaitBounded(seconds: 0.3) {
                !fixture.claude.controls.isEmpty || fixture.session.pendingClaudeSteeringInstructions.isEmpty
            }
            XCTAssertFalse(steerMovedEarly, "the steer left the queue or interrupted before the first message was registered")

            sendHold.release()
            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            XCTAssertTrue(fixture.claude.sentMessages[0].contains("first message"), fixture.claude.sentMessages[0])
            XCTAssertTrue(fixture.claude.sentMessages[1].contains("steer"), fixture.claude.sentMessages[1])
            XCTAssertEqual(fixture.claude.controls, [.interrupt])
            let runtime = try fixture.runtime()
            let firstTurn = fixture.claude.sentTurnIDs[0]
            let steerTurn = fixture.claude.sentTurnIDs[1]
            let stoppedFirstMessage = try await Self.eventsOfAMessageStoppedBeforeItsPromptCheck(turnID: firstTurn)
            try await fixture.awaitNextPublication {
                for event in stoppedFirstMessage {
                    await runtime.emit(event)
                }
                await fixture.answer(steerTurn, with: "steer answer", on: runtime)
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
            XCTAssertEqual(fixture.assistantTexts, ["steer answer"])
            XCTAssertEqual(fixture.errorTexts, ["prompt_check: the turn was stopped before its prompt was checked"])
            let result = await AgentRunSessionStore.snapshot(for: registration)
            XCTAssertEqual(result?.status, .completed)
            XCTAssertEqual(result?.latestAssistantPreview, "steer answer")
            XCTAssertNil(result?.statusText)
        }

        /// The first message is answered while a steer waits for Claude Code to say how it takes
        /// one, and the run waits for the steer. When the steer is then given up before its write,
        /// its text comes back and the run ends once, on the first message's outcome.
        func testRunEndsOnItsFirstAnswerWhenAHeldSteerIsGivenUp() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .undetermined
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)

            await fixture.answer(firstTurn, with: "first answer", on: runtime)
            try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
            let endedWithTheSteerQueued = await startupTestWaitBounded(seconds: 0.3) {
                !fixture.session.runState.isActive || !publications.revisions.isEmpty
            }
            XCTAssertFalse(endedWithTheSteerQueued, "the run ended while its steer was still queued")

            // Claude Code reports that it takes a steer only by interrupting. The process still
            // reports a turn in flight, and the interrupt times out, so the steer is given up
            // before anything is written.
            fixture.claude.interruptOutcome = .timedOut
            try await fixture.awaitNextPublication {
                fixture.claude.steeringSupport = .interruptOnly
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            XCTAssertEqual(fixture.draftText, "steer")
            XCTAssertEqual(fixture.assistantTexts, ["first answer"])
        }

        /// A steer whose delivery isn't known within the limit, because Claude Code hasn't said how
        /// it takes one, comes back unsent with one error row. The reply it was sent into goes on in
        /// the same row, and the run ends once, on the first message's outcome.
        func testSteerThatWaitsPastTheLimitComesBackUnsent() async throws {
            let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: 0.2)
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .undetermined
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            await runtime.emit(Self.content("first "))
            try await startupTestEventually { fixture.assistantTexts == ["first "] }

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { !fixture.draftText.isEmpty }
            await runtime.emit(Self.content("answer"))
            try await startupTestEventually { fixture.assistantTexts == ["first answer"] }

            XCTAssertEqual(fixture.draftText, "steer")
            XCTAssertEqual(fixture.errorTexts, [AgentModeRunService.claudeSteeringDeliveryTimeoutMessage])
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            XCTAssertEqual(fixture.claude.controls, [])
            XCTAssertEqual(fixture.session.runState, .running)
            try await fixture.awaitNextPublication {
                await fixture.answer(firstTurn, with: "first answer", on: runtime)
            }
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
            XCTAssertEqual(fixture.assistantTexts, ["first answer"])

            // The next run fails without an error of its own. The row about the steer isn't its reason.
            let secondTurn = try await fixture.sendHostTurn("second message")
            try await fixture.awaitNextPublication(ending: .failed) {
                await runtime.emit(.turnsCompleted(turnIDs: [secondTurn], status: .failed))
            }
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .failed])
            XCTAssertNil(fixture.session.latestRunFailureText())
        }

        /// A steer whose write failed after it was attempted ends the attempt as failed and stops
        /// the process, on both ways of sending it. Claude Code may have the steer, so the answer
        /// of the turn it steered, which arrived during the write, can't settle the attempt as
        /// completed. The steer keeps its row and doesn't come back, so it can't be sent twice. The
        /// steer queued behind it comes back, and the next message carries the handoff again.
        func testSteerWhoseWriteMayHaveReachedClaudeFailsTheAttempt() async throws {
            let cases: [(label: String, steeringSupport: NativeAgentRuntimeSteeringSupport)] = [
                ("interrupt path", .interruptOnly),
                ("during the reply", .duringReply)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = testCase.steeringSupport
                try await fixture.runHostTurn("first message", answer: "first answer")
                let runtime = try fixture.runtime()
                let wakeUp = UUID()
                await runtime.emit(.providerTurnStarted(turnID: wakeUp))
                try await startupTestEventually { fixture.session.claudeExpectedTurnIDs.contains(wakeUp) }
                let sendHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(sendHold)
                fixture.claude.sendHold = sendHold
                fixture.claude.failingSends = [.inputWriteFailed("broken pipe")]
                fixture.session.pendingHandoff = .init(payload: "handoff", createdAt: Date(), sourceItemID: nil)

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                let steerRow = try XCTUnwrap(fixture.userRowIDs.last, testCase.label)
                try await startupTestEventually { sendHold.isWaiting }
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "queued steer", tabID: fixture.tabID), .submitted, testCase.label)
                let queuedRow = try XCTUnwrap(fixture.userRowIDs.last, testCase.label)
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
                sendHold.release()

                try await startupTestEventually(seconds: 15) {
                    publications.revisions.count == 2 && !fixture.session.terminalCommitInProgress
                }
                XCTAssertEqual(publications.revisions.last?.terminalState, .failed, testCase.label)
                try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
                XCTAssertNil(fixture.session.claudeController, testCase.label)
                XCTAssertEqual(fixture.draftText, "queued steer", testCase.label)
                XCTAssertTrue(fixture.session.items.contains { $0.id == steerRow }, testCase.label)
                fixture.expectWithdrawn(queuedRow, testCase.label)
                let nextMessage = fixture.viewModel.prependPendingHandoffIfNeeded("next message", session: fixture.session)
                XCTAssertEqual(nextMessage, "handoff\n\nnext message", testCase.label)
            }
        }

        /// A follow-up queued behind a host run starts once that run's result publishes, and takes
        /// a provider turn that started while the result was still publishing as its predecessor.
        /// The follow-up is sent once and spends its estimate once, and no separate attempt is
        /// adopted.
        func testQueuedFollowUpOwnsAProviderTurnThatStartsAtItsBoundary() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            let first = try await fixture.sendHostTurn("first message")
            let followUpSubmission = UUID()
            fixture.session.pendingNonCodexUserInputTokenQueue.append(.init(submissionID: followUpSubmission, tokens: 7))
            fixture.session.startupTestQueueFollowUp("follow-up message", itemID: followUpSubmission)
            let runtime = try fixture.runtime()
            let wakeUp = UUID()
            let publicationHold = try await fixture.answerHoldingPublication(
                first,
                with: "first answer",
                publications: publications
            )
            await runtime.emit(.providerTurnStarted(turnID: wakeUp))
            await runtime.emit(Self.content("wake-up output"))
            try await startupTestEventually { fixture.coordinator.hasPendingProviderWork(for: fixture.session) }
            publicationHold.release()

            try await startupTestEventually(seconds: 15) { fixture.claude.sentMessages.count == 2 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            let followUp = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
            try await fixture.awaitNextPublication {
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
                await fixture.answer(followUp, with: "follow-up answer", on: runtime)
            }

            XCTAssertEqual(fixture.claude.sentMessages.filter { $0.contains("follow-up message") }.count, 1)
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .completed])
            XCTAssertEqual(fixture.session.pendingInstructions.count, 0)
            XCTAssertFalse(fixture.session.pendingNonCodexUserInputTokenQueue.contains { $0.submissionID == followUpSubmission })
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "wake-up output", "follow-up answer"])
        }

        /// A provider turn left to a start that held admission and never took it is offered for
        /// adoption again once admission is free.
        func testProviderTurnLeftToAStartThatNeverTookItIsAdoptedOnceAdmissionFrees() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.runHostTurn("first message", answer: "first answer")
            let otherStart = try XCTUnwrap(fixture.session.installStartupTicketIfAbsent())
            let wakeUp = try await fixture.startProviderTurn(events: [Self.content("wake-up output")])
            try await startupTestEventually { !fixture.coordinator.test_providerAdoptionInFlight(for: fixture.session) }
            XCTAssertNil(fixture.session.activeRunOwnership)

            let runtime = try fixture.runtime()
            try await fixture.awaitNextPublication {
                otherStart.resolve(.cancelled)
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .completed])
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "wake-up output"])
        }

        // MARK: - Steering during a reply

        /// A steer sent while the first message is still being written waits, and keeps waiting
        /// while Claude Code hasn't said how it takes a steer. Once it says it takes one during the
        /// reply, the steer is written once, after the first message, and nothing is interrupted.
        func testSteerAcceptedBeforeTheFirstMessageIsSentAfterItWithoutAnInterrupt() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .undetermined
            let sendHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(sendHold)
            fixture.claude.sendHold = sendHold
            let start = try fixture.submit("first message")
            try await startupTestJoin(start.task)
            try await startupTestEventually { sendHold.isWaiting }
            // The first message's own send has passed its check for a turn to interrupt.
            fixture.claude.reportsTurnInFlight = true
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { fixture.session.claudeSteeringFlush != nil }

            sendHold.release()
            try await startupTestEventually { fixture.claude.sentMessages.count == 1 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            let movedWhileUndetermined = await startupTestWaitBounded(seconds: 0.3) {
                fixture.claude.sentMessages.count > 1 || !fixture.claude.controls.isEmpty
            }
            XCTAssertFalse(movedWhileUndetermined, "the steer was sent before Claude Code said how it takes one")

            fixture.claude.steeringSupport = .duringReply
            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertTrue(fixture.claude.sentMessages[0].contains("first message"), fixture.claude.sentMessages[0])
            XCTAssertTrue(fixture.claude.sentMessages[1].contains("steer"), fixture.claude.sentMessages[1])
            XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply])
            XCTAssertEqual(fixture.claude.controls, [])
            let runtime = try fixture.runtime()
            let firstTurn = fixture.claude.sentTurnIDs[0]
            let steerTurn = fixture.claude.sentTurnIDs[1]
            try await fixture.awaitNextPublication {
                await fixture.answer(firstTurn, with: "first answer", on: runtime)
                await fixture.answer(steerTurn, with: "steer answer", on: runtime)
            }
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
        }

        /// The first message ends while a steer is being written into its reply. The steer holds
        /// the run until it is answered, and the first message's outcome counts: nothing
        /// interrupted it, so its failure is real.
        func testDirectSteerInPreparationKeepsTheFirstOutcome() async throws {
            let cases: [(label: String, firstStatus: NativeAgentRuntimeTurnStatus, terminalState: AgentSessionRunState)] = [
                ("the first message completes", .completed, .completed),
                ("the first message fails", .failed, .failed)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = .duringReply
                let firstTurn = try await fixture.sendHostTurn("first message")
                let runtime = try fixture.runtime()
                let preparationHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(preparationHold)
                fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                try await startupTestEventually { preparationHold.isWaiting }
                await runtime.emit(.stream(AIStreamResult(type: "final_content", text: "first answer")))
                await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: testCase.firstStatus))
                try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
                preparationHold.release()
                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                let endedBeforeTheSteerWasAnswered = await startupTestWaitBounded(seconds: 0.3) {
                    !publications.revisions.isEmpty
                }
                XCTAssertFalse(endedBeforeTheSteerWasAnswered, testCase.label)

                await fixture.answer(fixture.claude.sentTurnIDs[1], with: "steer answer", on: runtime)
                try await startupTestEventually(seconds: 15) {
                    publications.revisions.count == 1
                        && !fixture.session.terminalCommitInProgress
                        && !fixture.session.runState.isActive
                }
                XCTAssertEqual(publications.revisions.map(\.terminalState), [testCase.terminalState], testCase.label)
                XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply], testCase.label)
                XCTAssertEqual(fixture.claude.controls, [], testCase.label)
            }
        }

        /// A turn Claude Code started by itself after the first message is still running when a
        /// steer is written into the reply. The steer joins that work instead of replacing it, so
        /// the turn's failure still fails the run.
        func testDirectSteerKeepsALiveProviderTurnsFailure() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .duringReply
            let firstTurn = try await fixture.sendHostTurn("first message")
            let runtime = try fixture.runtime()
            let wakeUp = UUID()
            await runtime.emit(.providerTurnStarted(turnID: wakeUp))
            try await startupTestEventually { fixture.session.claudeLiveSuccessorTurnIDs.contains(wakeUp) }

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply])
            let steerTurn = fixture.claude.sentTurnIDs[1]
            await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .failed))
            await fixture.answer(firstTurn, with: "first answer", on: runtime)
            await fixture.answer(steerTurn, with: "steer answer", on: runtime)

            try await startupTestEventually(seconds: 15) {
                publications.revisions.count == 1
                    && !fixture.session.terminalCommitInProgress
                    && !fixture.session.runState.isActive
            }
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.failed])
        }

        /// An approval that arrives after a steer was accepted stays open when the steer is written
        /// during the reply: Claude Code gets no answer to the approval and no interrupt.
        func testDirectSteerLeavesALaterApprovalOpen() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .duringReply
            _ = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            // The steer is held while it reads how the process takes a steer.
            let steeringSupportHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(steeringSupportHold)
            fixture.claude.steeringSupportHold = steeringSupportHold

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { steeringSupportHold.isWaiting }
            await runtime.emit(.approvalRequest(startupTestClaudeApprovalRequest(id: "tool-permission")))
            try await startupTestEventually { fixture.session.runState == .waitingForApproval }
            steeringSupportHold.release()

            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply])
            XCTAssertEqual(fixture.claude.controls, [])
            XCTAssertEqual(fixture.session.pendingApproval?.requestID, .claudeControl("tool-permission"))
            XCTAssertEqual(fixture.session.runState, .waitingForApproval)
        }

        /// The process a steer was chosen to join changes after the choice and before the write:
        /// its launch settings change, its process ends, or another controller is attached. The
        /// steer comes back unsent, and nothing is interrupted, restarted, or answered: an approval
        /// that was open stays open, and the run ends once on the first message's outcome.
        func testDirectSteerWhoseProcessChangedAfterTheChoiceComesBackUnsent() async throws {
            enum Change: Equatable {
                case launchSettings, processEnded, otherController
            }
            let cases: [(label: String, change: Change, terminalState: AgentSessionRunState)] = [
                ("launch settings changed", .launchSettings, .completed),
                ("process ended", .processEnded, .failed),
                ("another controller attached", .otherController, .completed)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = .duringReply
                let firstTurn = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let runtime = try fixture.runtime()
                await runtime.emit(Self.content("first"))
                try await startupTestEventually { fixture.assistantTexts == ["first"] }
                // The steer is held after its delivery is chosen, while its text is prepared.
                let preparationHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(preparationHold)
                fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                try await startupTestEventually { preparationHold.isWaiting }
                await runtime.emit(.approvalRequest(startupTestClaudeApprovalRequest(id: "tool-permission")))
                try await startupTestEventually { fixture.session.runState == .waitingForApproval }
                switch testCase.change {
                case .launchSettings:
                    fixture.session.permissionProfile = .providerOverride(.claude(.autoApproveEdits))
                case .processEnded:
                    await runtime.finishEventStream()
                case .otherController:
                    fixture.session.claudeController = fixture.claude.makeRuntime(runID: UUID())
                }
                preparationHold.release()

                try await startupTestEventually { !fixture.draftText.isEmpty }
                XCTAssertEqual(fixture.draftText, "steer", testCase.label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
                XCTAssertEqual(fixture.claude.controls, [], testCase.label)
                XCTAssertEqual(fixture.claude.sessionStarts, 1, testCase.label)
                if testCase.change != .processEnded {
                    XCTAssertEqual(fixture.session.pendingApproval?.requestID, .claudeControl("tool-permission"), testCase.label)
                    XCTAssertEqual(fixture.errorTexts, [ClaudeAgentModeCoordinator.steerTargetLostMessage], testCase.label)
                    await fixture.answer(firstTurn, with: "first answer", on: runtime)
                }
                try await startupTestEventually(seconds: 15) {
                    publications.revisions.count == 1
                        && !fixture.session.terminalCommitInProgress
                        && !fixture.session.runState.isActive
                }
                XCTAssertEqual(publications.revisions.map(\.terminalState), [testCase.terminalState], testCase.label)
                // The error row about the steer doesn't split the answer it came in the middle of.
                let answer = testCase.change == .processEnded ? "first" : "first answer"
                XCTAssertEqual(fixture.assistantTexts, [answer], testCase.label)
            }
        }

        /// The first message is answered while a steer is held in the flush, and then the process
        /// exits. The answer stands: the run ends once as completed, and the steer comes back once,
        /// unsent and with no error row, since the run is over when the flush resumes. On the
        /// interrupt path the held steer protected the first message, so its answer counts once the
        /// steer is given up.
        func testFinishedAnswerStandsWhenTheProcessExitsWhileASteerIsHeld() async throws {
            enum Hold {
                /// While the process says how it takes a steer.
                case deliveryChoice
                /// After the delivery is chosen, while the steer's text is prepared.
                case textPreparation
            }
            let cases: [(label: String, steeringSupport: NativeAgentRuntimeSteeringSupport, hold: Hold)] = [
                ("during the reply", .duringReply, .textPreparation),
                ("interrupt path", .interruptOnly, .textPreparation),
                ("held while the delivery is chosen", .duringReply, .deliveryChoice)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = testCase.steeringSupport
                let firstTurn = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let runtime = try fixture.runtime()
                let preparationHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(preparationHold)
                switch testCase.hold {
                case .deliveryChoice:
                    fixture.claude.steeringSupportHold = preparationHold
                case .textPreparation:
                    fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }
                }

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                try await startupTestEventually { preparationHold.isWaiting }
                let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)
                await fixture.answer(firstTurn, with: "first answer", on: runtime)
                try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }

                try await fixture.awaitNextPublication {
                    await runtime.finishEventStream()
                }
                preparationHold.release()
                try await startupTestJoin(flush)

                XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed], testCase.label)
                XCTAssertEqual(fixture.draftText, "steer", testCase.label)
                XCTAssertEqual(fixture.errorTexts, [], testCase.label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
                XCTAssertEqual(fixture.assistantTexts, ["first answer"], testCase.label)
            }
        }

        /// The process exits as a steer's send interrupts the first message, after the send found
        /// the process usable and before it writes. The send doesn't open an event stream for the
        /// exited process, which would take the attempt off the stream that ended. The steer comes
        /// back unsent once, and the run ends once, as failed, when the old stream ends.
        func testSteerWhoseProcessExitsAfterTheCheckOpensNoEventStream() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .interruptOnly
            _ = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            fixture.claude.exitsWhenInterrupted = true

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually(seconds: 15) {
                publications.revisions.count == 1
                    && !fixture.session.terminalCommitInProgress
                    && !fixture.session.runState.isActive
            }
            // Once the flush is done, any second return of the steer has happened.
            try await startupTestEventually {
                fixture.session.claudeSteeringFlush == nil && !fixture.draftText.isEmpty
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.failed])
            XCTAssertEqual(fixture.draftText, "steer")
            XCTAssertEqual(fixture.claude.eventStreamsReopened, 0)
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            XCTAssertEqual(fixture.claude.sessionStarts, 1)
        }

        /// The saved conversation can't be resumed twice in a row, so a new one starts with the earlier
        /// exchange as text. A steer that waits meanwhile isn't part of that text, because it's sent
        /// by itself afterwards.
        func testTextForANewConversationLeavesOutAWaitingSteer() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .duringReply
            fixture.session.setItemsSilently(
                [.user("earlier question", sequenceIndex: 0), .assistant("earlier answer", sequenceIndex: 1)],
                reason: .persistedSessionHydration
            )
            fixture.session.nextSequenceIndex = 2
            fixture.session.providerSessionID = "saved-session"
            fixture.claude.failingStarts = [.processNotRunning, .initializationFailed("no conversation found")]
            // The first failed resume waits here for its process to stop.
            let shutdownHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(shutdownHold)
            fixture.claude.shutdownHold = shutdownHold

            let start = try fixture.submit("next message")
            try await startupTestJoin(start.task)
            try await startupTestEventually { shutdownHold.isWaiting }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "waiting steer", tabID: fixture.tabID), .submitted)
            shutdownHold.release()
            try await startupTestEventually(seconds: 15) { !fixture.claude.sentMessages.isEmpty }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            try await startupTestEventually(seconds: 15) { fixture.claude.sentMessages.count == 2 }

            let newConversation = fixture.claude.sentMessages[0]
            XCTAssertTrue(newConversation.contains("</forked_session>"), newConversation)
            XCTAssertTrue(newConversation.contains("earlier answer"), newConversation)
            XCTAssertFalse(newConversation.contains("waiting steer"), newConversation)
            XCTAssertTrue(fixture.claude.sentMessages[1].contains("waiting steer"), fixture.claude.sentMessages[1])
        }

        /// The run asks the user a question while an `agent_run` steer waits to be sent. The steer goes
        /// back, and the note says that the run is waiting, not that it ended.
        func testAgentRunSteerReturnedDuringAQuestionIsReportedAsSuch() async throws {
            let fixture = makeFixture()
            try await fixture.activateMCPControl()
            fixture.claude.steeringSupport = .duringReply
            _ = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let supportHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(supportHold)
            fixture.claude.steeringSupportHold = supportHold
            _ = try await fixture.viewModel.mcpDispatchInstruction(
                sessionID: fixture.sessionID,
                text: "agent steer",
                allowStartingRun: false
            )
            try await startupTestEventually { supportHold.isWaiting }
            fixture.session.runState = .waitingForQuestion
            supportHold.release()

            try await startupTestEventually { fixture.session.pendingClaudeSteeringInstructions.isEmpty }
            XCTAssertEqual(
                fixture.session.claudeUndeliveredAgentRunSteerNotes,
                [AgentModeRunService.ClaudeUnsentSteerReason.runAwaitsInput.agentRunNote]
            )
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
        }

        /// A run ends while its flush still prepares a steer. The next run's steer gets a flush of its
        /// own at once, and the ended run's flush leaves that one alone when it finishes.
        func testNextRunSendsItsSteerWhileTheEndedRunsFlushIsHeld() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .duringReply
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            let preparationHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(preparationHold)
            fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "old steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { preparationHold.isWaiting }
            let endedRunsFlush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task)
            await fixture.answer(firstTurn, with: "first answer", on: runtime)
            try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
            try await fixture.awaitNextPublication {
                await runtime.finishEventStream()
            }
            fixture.viewModel.test_beforeSteeringTextPreparation = nil

            _ = try await fixture.sendHostTurn("second message")
            let sendHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(sendHold)
            fixture.claude.sendHold = sendHold
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "new steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { sendHold.isWaiting }
            preparationHold.release()
            try await startupTestJoin(endedRunsFlush)
            XCTAssertEqual(fixture.session.claudeSteeringFlush?.attemptID, fixture.session.activeRunAttemptID)
            sendHold.release()
            try await startupTestEventually { fixture.claude.sentMessages.count == 3 }

            XCTAssertTrue(fixture.claude.sentMessages[2].contains("new steer"), fixture.claude.sentMessages[2])
            XCTAssertEqual(fixture.draftText, "old steer")
        }

        /// The process ends while an interrupt-path steer's text is prepared. The send starts no
        /// process for the steer and interrupts nothing: the steer comes back unsent with one error
        /// row, and the run goes on and ends on the first message's outcome.
        func testSteerWhoseProcessEndsDuringPreparationStartsNoProcess() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            fixture.claude.steeringSupport = .interruptOnly
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            let preparationHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(preparationHold)
            fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }

            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { preparationHold.isWaiting }
            await runtime.exitKeepingEventStreamOpen()
            preparationHold.release()

            try await startupTestEventually { !fixture.draftText.isEmpty }
            XCTAssertEqual(fixture.draftText, "steer")
            XCTAssertEqual(fixture.errorTexts, [ClaudeAgentModeCoordinator.steerTargetLostMessage])
            XCTAssertEqual(fixture.claude.sessionStarts, 1)
            XCTAssertEqual(fixture.claude.runtimesCreated, 1)
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            XCTAssertEqual(fixture.claude.controls, [])
            try await fixture.awaitNextPublication {
                await fixture.answer(firstTurn, with: "first answer", on: runtime)
            }
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
        }

        /// A steer that finds the permission setting already changed when its delivery is chosen goes
        /// the interrupt path, which restarts the live process with the new setting. The new process
        /// starts with one connection policy, for the same run and conversation. The steer goes to it
        /// once, the standard way, and the run ends on its answer. A steer sent without another
        /// change starts no process and leaves no policy. This holds in both directions of the
        /// change, and during a turn Claude Code started by itself.
        func testSteerAfterAnEarlierSettingsChangeRestartsTheProcess() async throws {
            typealias Level = ClaudeAgentToolPreferences.PermissionLevel
            let cases: [(label: String, duringProviderTurn: Bool, before: Level, after: Level)] = [
                ("Full Access to Require Approval", false, .fullAccess, .requireApproval),
                ("Require Approval to Full Access", false, .requireApproval, .fullAccess),
                ("during a turn Claude Code started", true, .fullAccess, .requireApproval)
            ]
            for testCase in cases {
                let label = testCase.label
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = .duringReply
                fixture.setPermission(testCase.before)
                let runID = try await fixture.startReplyRunningATool(duringProviderTurn: testCase.duringProviderTurn)
                let userRowsBefore = fixture.userRowIDs.count
                let shutdownHold = fixture.holdShutdowns()

                fixture.setPermission(testCase.after)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, label)
                try await startupTestEventually { shutdownHold.isWaiting }
                XCTAssertEqual(fixture.claude.controls, [.interrupt], label)
                shutdownHold.release()
                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 1], label)
                XCTAssertEqual(fixture.claude.runtimeRunIDs, [runID, runID], label)
                XCTAssertEqual(fixture.claude.sessionStartTargets, [nil, "startup-test-claude"], label)
                XCTAssertEqual(
                    fixture.claude.launchSettings.map { $0?.permissionMode },
                    [testCase.before.permissionMode, testCase.after.permissionMode],
                    label
                )
                XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .standard], label)
                XCTAssertEqual(fixture.claude.events.last, .messageSent(runtime: 1), label)
                XCTAssertTrue(fixture.claude.sentMessages[1].contains("steer"), fixture.claude.sentMessages[1])
                XCTAssertEqual(fixture.userRowIDs.count, userRowsBefore + 1, label)

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "second steer", tabID: fixture.tabID), .submitted, label)
                try await startupTestEventually { fixture.claude.sentMessages.count == 3 }
                XCTAssertEqual(fixture.claude.sentDeliveries.last, .duringReply, label)
                XCTAssertEqual(fixture.claude.runtimesCreated, 2, label)
                let remaining = await fixture.claude.pendingPolicyCount(runID: runID)
                XCTAssertEqual(remaining, 0, label)

                let runtime = try fixture.runtime()
                let steerTurns = Array(fixture.claude.sentTurnIDs.suffix(2))
                try await startupTestEventually { fixture.session.claudeExpectedTurnIDs.isSuperset(of: steerTurns) }
                try await fixture.awaitNextPublication {
                    await runtime.emit(.stream(AIStreamResult(type: "final_content", text: "steer answer")))
                    await runtime.emit(.turnsCompleted(turnIDs: steerTurns, status: .completed))
                }
                let answers = testCase.duringProviderTurn ? ["first answer", "steer answer"] : ["steer answer"]
                XCTAssertEqual(fixture.assistantTexts, answers, label)
                XCTAssertEqual(publications.revisions.map(\.terminalState), answers.map { _ in .completed }, label)
            }
        }

        func testProviderCancellationKeepsTheLeaseForTheNextAdoptedTurn() async throws {
            let fixture = makeFixture()
            let (runID, cancelled) = try await fixture.startReplacementWithUnusedPolicy(adopted: true)
            let runtime = try fixture.runtime()
            try await fixture.awaitNextPublication(ending: .cancelled) {
                await runtime.emit(.turnsCompleted(turnIDs: [cancelled], status: .cancelled))
            }
            try await fixture.awaitLastRunTeardown()
            let left = await fixture.claude.pendingPolicyCount(runID: runID)
            XCTAssertEqual(left, 0)

            fixture.claude.processStartsUsePolicies = true
            let next = UUID()
            await runtime.emit(.providerTurnStarted(turnID: next))
            try await startupTestEventually { fixture.session.claudeExpectedTurnIDs.contains(next) }
            fixture.claude.reportsTurnInFlight = true
            fixture.setPermission(.fullAccess)
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "second steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { fixture.claude.sentMessages.count == 3 }
            XCTAssertEqual(fixture.claude.runtimeRunIDs, [runID, runID, runID])
            XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 1, 1])
            let steer = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
            let replacement = try fixture.runtime()
            try await fixture.awaitNextPublication {
                await fixture.answer(steer, with: "steer answer", on: replacement)
            }
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "steer answer"])
        }

        func testLateCleanupAfterProviderCancellationKeepsTheNextMessageRunning() async throws {
            for adopted in [false, true] {
                let fixture = makeFixture()
                let (runID, steer) = try await fixture.startReplacementWithUnusedPolicy(adopted: adopted)
                let runtime = try fixture.runtime()
                let finishCleanup = try fixture.holdAttemptCleanup()
                try await fixture.awaitNextPublication(ending: .cancelled) {
                    await runtime.emit(.turnsCompleted(turnIDs: [steer], status: .cancelled))
                }

                try await fixture.checkNextMessageDuringCleanup(finishCleanup)
                XCTAssertEqual(fixture.session.runID, runID)
                XCTAssertEqual(fixture.claude.runtimesCreated, 2)
            }
        }

        func testLateCleanupAfterFailedResumeLeavesTheNextStartAlone() async throws {
            let fixture = makeFixture()
            fixture.session.providerSessionID = "saved-session"
            fixture.claude.processStartsUsePolicies = false
            fixture.claude.failingStarts = [.processNotRunning, .processNotRunning, .processNotRunning]
            let setup = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(setup)
            fixture.claude.eventSetupHolds[2] = setup
            _ = try fixture.submit("resume")
            try await startupTestEventually { setup.isWaiting }
            let finishCleanup = try fixture.holdAttemptCleanup()
            try await fixture.awaitNextPublication(ending: .failed) {
                setup.release()
            }
            XCTAssertEqual(fixture.claude.sessionStartTargets, ["saved-session", "saved-session", nil])
            try await fixture.checkNextMessageDuringCleanup(finishCleanup)
        }

        /// Hiding Agent Mode while the old process exits after a settings change doesn't end the
        /// reply. The new process starts without a connection policy and gets the steer once, and the
        /// run ends on its answer.
        func testHidingAgentModeDuringARestartKeepsTheReply() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .duringReply
            fixture.setPermission(.fullAccess)
            _ = try await fixture.startReplyRunningATool(duringProviderTurn: false)
            let shutdownHold = fixture.holdShutdowns()
            fixture.setPermission(.requireApproval)
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { shutdownHold.isWaiting }

            fixture.viewModel.setAgentModeActive(false)
            shutdownHold.release()

            try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
            XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 0])
            XCTAssertTrue(fixture.claude.sentMessages[1].contains("steer"), fixture.claude.sentMessages[1])
            let runtime = try fixture.runtime()
            let steerTurn = fixture.claude.sentTurnIDs[1]
            try await fixture.awaitNextPublication {
                await fixture.answer(steerTurn, with: "steer answer", on: runtime)
            }
            XCTAssertEqual(fixture.claude.sentMessages.count, 2)
            XCTAssertEqual(fixture.assistantTexts, ["steer answer"])
        }

        /// A run start waits up to 10 seconds for its MCP connection and then looks for the run's
        /// route, which revokes the run when there is none. A steer after a settings change keeps the
        /// old process until that is decided, so the decision can't revoke the new process's policy.
        /// The first case ends an open wait. In the second the wait is over and the lookup is held.
        func testSettingsChangeWaitsForTheRoutingDecision() async throws {
            let network = ServerNetworkManager.shared
            let cases: [(label: String, lookupIsHeld: Bool, decision: MCPRoutingWaitOutcome)] = [
                ("the wait is open", false, .routed),
                ("the lookup is held", true, .timedOutBeforeConnection)
            ]
            for testCase in cases {
                let label = testCase.label
                let fixture = makeFixture()
                fixture.claude.steeringSupport = .duringReply
                fixture.setPermission(.fullAccess)
                if testCase.lookupIsHeld {
                    addTeardownBlock { await network.debugResumeConfirmOrFence() }
                    await network.debugSuspendNextConfirmOrFence()
                }
                _ = try await fixture.sendHostTurn("first message", routed: false)
                let runID = try XCTUnwrap(fixture.session.runID, label)
                try await fixture.runtime().emit(Self.runningTool(invocationID: UUID()))
                fixture.claude.reportsTurnInFlight = true
                let reachedTheWait = await MCPWindowTestSupport.waitUntil(timeout: .seconds(15)) {
                    if testCase.lookupIsHeld {
                        return await network.debugIsConfirmOrFenceSuspended()
                    }
                    return await MCPRoutingWaiter.debugContinuationCount(runID: runID) == 1
                }
                XCTAssertTrue(reachedTheWait, label)
                let firstController = fixture.session.claudeController
                let shutdownHold = fixture.holdShutdowns()

                fixture.setPermission(.requireApproval)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, label)
                if testCase.lookupIsHeld {
                    let endedTheWait = await MCPWindowTestSupport.waitUntil {
                        guard fixture.claude.controls == [.interrupt] else { return false }
                        return await MCPRoutingWaiter.currentTerminalOutcome(runID: runID) == .routed
                    }
                    XCTAssertTrue(endedTheWait, label)
                    let leftTheProcess = await startupTestWaitBounded(seconds: 0.3) {
                        fixture.session.claudeController !== firstController || fixture.claude.shutdownsStarted > 0
                    }
                    XCTAssertFalse(leftTheProcess, "\(label): the old process went before the decision")
                    await network.debugResumeConfirmOrFence()
                }
                try await startupTestEventually { shutdownHold.isWaiting }
                let openWaits = await MCPRoutingWaiter.debugContinuationCount(runID: runID)
                XCTAssertEqual(openWaits, 0, label)
                let decision = await fixture.session.claudeBootstrapLease?.currentRoutingTerminalOutcome()
                XCTAssertEqual(decision, testCase.decision, label)
                shutdownHold.release()

                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 1], label)
                let runtime = try fixture.runtime()
                let steerTurn = fixture.claude.sentTurnIDs[1]
                try await fixture.awaitNextPublication {
                    await fixture.answer(steerTurn, with: "steer answer", on: runtime)
                }
                XCTAssertEqual(fixture.assistantTexts, ["steer answer"], label)
            }
        }

        /// Stop after a new process got its connection policy and before its MCP helper connects
        /// leaves no policy for the stopped run, during a reply to a message and during a turn Claude
        /// Code started by itself. The next message is sent while the stopped process still shuts
        /// down. Its process starts with its own policy only, and that teardown leaves it alone.
        func testStoppedReplacementLeavesNoPolicy() async throws {
            for duringProviderTurn in [false, true] {
                let label = duringProviderTurn ? "a turn Claude Code started" : "a reply to a message"
                let fixture = makeFixture()
                let (stoppedRunID, _) = try await fixture.startReplacementWithUnusedPolicy(adopted: duringProviderTurn)

                let shutdownHold = fixture.holdShutdowns()
                let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID, completion: .terminalTeardownCompleted) }
                fixture.cleanup.join(stop)
                // The stopped attempt's own cleanup is done when its process starts to shut down. The
                // next message's policy would replace one left in this tab, so this comes before it.
                try await startupTestEventually { shutdownHold.isWaiting }
                let left = await fixture.claude.pendingPolicyCount(runID: stoppedRunID)
                XCTAssertEqual(left, 0, label)

                let next = try fixture.submit("next message")
                try await startupTestJoin(next.task)
                let nextRunID = try XCTUnwrap(fixture.session.runID, label)
                XCTAssertNotEqual(nextRunID, stoppedRunID, label)
                let nextIsArmed = await MCPWindowTestSupport.waitUntil {
                    await fixture.claude.pendingPolicyCount(runID: nextRunID) == 1
                }
                XCTAssertTrue(nextIsArmed, label)
                shutdownHold.release()
                try await startupTestJoin(stop)
                try await startupTestEventually { fixture.claude.sentMessages.count == 3 }
                XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 1, 1], label)
                let kept = await fixture.claude.pendingPolicyCount(runID: nextRunID)
                XCTAssertEqual(kept, 1, label)
            }
        }

        /// The steer B was written into A's reply, and then the launch settings changed. The steer C
        /// would need a new process while B is still unresolved, so C comes back unsent with the
        /// reason. Nothing is interrupted or restarted, and B settles by itself: Claude Code answers
        /// it, or a prompt hook rejects it, which fails the run.
        func testSteerThatNeedsANewProcessComesBackWhileAnEarlierSteerIsUnresolved() async throws {
            let cases: [(label: String, hookRejectsB: Bool, cFromAgentRun: Bool)] = [
                ("B is answered, C typed in the app", false, false),
                ("B is answered, C sent through agent_run", false, true),
                ("a hook rejects B, C typed in the app", true, false),
                ("a hook rejects B, C sent through agent_run", true, true)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = .duringReply
                let turnA = try await fixture.sendHostTurn("A")
                fixture.claude.reportsTurnInFlight = true
                let runtime = try fixture.runtime()
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "B", tabID: fixture.tabID), .submitted, testCase.label)
                try await startupTestEventually { fixture.session.claudeExpectedTurnIDs.count == 2 }
                let turnB = try XCTUnwrap(fixture.claude.sentTurnIDs.last, testCase.label)
                fixture.session.permissionProfile = .providerOverride(.claude(.autoApproveEdits))

                if testCase.cFromAgentRun {
                    _ = try await fixture.viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "C",
                        allowStartingRun: false
                    )
                } else {
                    XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "C", tabID: fixture.tabID), .submitted, testCase.label)
                }
                let refusal = AgentModeRunService.ClaudeUnsentSteerReason.blockedByEarlierSteer.agentRunNote
                try await startupTestEventually { !fixture.errorTexts.isEmpty && fixture.session.claudeSteeringFlush == nil }
                XCTAssertEqual(
                    fixture.errorTexts,
                    [testCase.cFromAgentRun ? refusal : ClaudeAgentModeCoordinator.steerBlockedByEarlierSteerMessage],
                    testCase.label
                )
                XCTAssertEqual(fixture.draftText, testCase.cFromAgentRun ? "" : "C", testCase.label)

                let ending: AgentSessionRunState = testCase.hookRejectsB ? .failed : .completed
                try await fixture.awaitNextPublication(ending: ending) {
                    if testCase.hookRejectsB {
                        await runtime.emit(.stream(AIStreamResult(type: "error", text: "blocked by a hook")))
                        await runtime.emit(.turnsCompleted(turnIDs: [turnB], status: .failed))
                        await fixture.answer(turnA, with: "answer A", on: runtime)
                    } else {
                        await fixture.answer(turnA, with: "answer A", on: runtime)
                        await runtime.emit(.answerEnded)
                        await fixture.answer(turnB, with: "answer B", on: runtime)
                    }
                }

                XCTAssertEqual(publications.revisions.map(\.terminalState), [ending], testCase.label)
                XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply], testCase.label)
                XCTAssertEqual(fixture.claude.controls, [], testCase.label)
                XCTAssertEqual(fixture.claude.runtimesCreated, 1, testCase.label)
                let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, testCase.label)
                let statusText = [
                    testCase.hookRejectsB ? "blocked by a hook" : nil,
                    testCase.cFromAgentRun ? refusal : nil
                ].compactMap(\.self)
                XCTAssertEqual(published.statusText, statusText.isEmpty ? nil : statusText.joined(separator: " "), testCase.label)
                if !testCase.hookRejectsB {
                    XCTAssertEqual(fixture.assistantTexts, ["answer A", "answer B"], testCase.label)
                }
            }
        }

        /// A steer restarts the process because the launch settings changed, and the new process
        /// fails to start. Nothing is left to answer the first message, so the run ends once as
        /// failed for that reason, and leaves no connection policy. A steer typed in the app comes back
        /// once, unsent. One sent through `agent_run` is reported next to the reason.
        func testSteerWhoseRestartFailsToStartEndsTheRun() async throws {
            for fromAgentRun in [false, true] {
                let label = fromAgentRun ? "sent through agent_run" : "typed in the app"
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = .duringReply
                _ = try await fixture.sendHostTurn("first message")
                let runID = try XCTUnwrap(fixture.session.runID, label)
                fixture.setPermission(.autoApproveEdits)
                // A new process can't fix this failure, so the start isn't retried.
                fixture.claude.failingStarts = [.liveModelSwitchRequiresRestart]
                // The failed process's helper never connects.
                fixture.claude.processStartsUsePolicies = false

                try await fixture.awaitNextPublication(ending: .failed) {
                    if fromAgentRun {
                        _ = try? await fixture.viewModel.mcpDispatchInstruction(
                            sessionID: fixture.sessionID,
                            text: "steer",
                            allowStartingRun: false
                        )
                    } else {
                        XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
                    }
                }

                XCTAssertEqual(publications.revisions.map(\.terminalState), [.failed], label)
                XCTAssertEqual(fixture.draftText, fromAgentRun ? "" : "steer", label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, label)
                XCTAssertEqual(fixture.claude.sessionStarts, 2, label)
                let failure = try XCTUnwrap(fixture.errorTexts.first, label)
                XCTAssertTrue(failure.hasPrefix("Claude native start failed"), "\(label): \(failure)")
                XCTAssertEqual(fixture.errorTexts.count, 1, label)
                let note = AgentModeRunService.ClaudeUnsentSteerReason.sendFailed(failure).agentRunNote
                let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, label)
                XCTAssertEqual(published.statusText, fromAgentRun ? "\(failure) \(note)" : failure, label)
                XCTAssertEqual(fixture.claude.pendingPoliciesAtProcessStarts, [1, 1], label)
                try await fixture.awaitLastRunTeardown()
                let remaining = await fixture.claude.pendingPolicyCount(runID: runID)
                XCTAssertEqual(remaining, 0, label)
            }
        }

        /// The steer's final-only reply arrives before the first message's completion, which waits
        /// for Claude Code to report idle. Each answer keeps its own row, and `agent_run` returns
        /// both with a blank line between them. An error row between them, which didn't end the run,
        /// doesn't cut the first one off.
        func testSeparateAnswersKeepTheirRowsAndASeparator() async throws {
            for errorBetweenTheAnswers in [false, true] {
                let label = errorBetweenTheAnswers ? "an error row between the answers" : "nothing between the answers"
                let fixture = makeFixture()
                try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = .duringReply
                let firstTurn = try await fixture.sendHostTurn("first message")
                let runtime = try fixture.runtime()
                _ = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "steer",
                    allowStartingRun: false
                )
                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                XCTAssertEqual(fixture.claude.sentDeliveries, [.standard, .duringReply], label)
                let steerTurn = fixture.claude.sentTurnIDs[1]

                try await fixture.awaitNextPublication {
                    await runtime.emit(.stream(AIStreamResult(type: "final_content", text: "first answer")))
                    await runtime.emit(.answerEnded)
                    if errorBetweenTheAnswers {
                        await runtime.emit(.error("The run goes on after this error."))
                    }
                    await runtime.emit(.stream(AIStreamResult(type: "final_content", text: "steer answer")))
                    await runtime.emit(.answerEnded)
                    await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: .completed))
                    await runtime.emit(.turnsCompleted(turnIDs: [steerTurn], status: .completed))
                }

                XCTAssertEqual(fixture.assistantTexts, ["first answer", "steer answer"], label)
                XCTAssertEqual(
                    fixture.viewModel.mcpSnapshot(for: fixture.session)?.latestAssistantPreview,
                    "first answer\n\nsteer answer",
                    label
                )
            }
        }

        /// A turn Claude Code reports no usage for is saved with the app's estimate of its input. A
        /// steer counts there once when it's delivered, and not at all when it's refused.
        func testOnlyADeliveredSteerCountsOnceInTheTurnsEstimatedInput() async throws {
            let cases: [(label: String, steeringSupport: NativeAgentRuntimeSteeringSupport, failure: NativeAgentRuntimeControllerError?)] = [
                ("written during the reply", .duringReply, nil),
                ("written after an interrupt", .interruptOnly, nil),
                ("refused", .duringReply, .processNotRunning)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let sendHold = try await fixture.sendFirstMessageHoldingLaterSends(steeringSupport: testCase.steeringSupport).sendHold
                fixture.claude.failingSends = testCase.failure.map { [$0] } ?? []
                let before = try XCTUnwrap(fixture.session.activeNonCodexTurnTokenAccumulator, testCase.label).estimatedUserInputTokens

                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                // The flush hasn't run yet, so the steer's estimate is still queued.
                let steerRow = try XCTUnwrap(fixture.userRowIDs.last, testCase.label)
                let queued = try XCTUnwrap(
                    fixture.session.pendingNonCodexUserInputTokenQueue.first { $0.submissionID == steerRow },
                    testCase.label
                ).tokens
                XCTAssertGreaterThan(queued, 0, testCase.label)
                try await startupTestEventually { sendHold.isWaiting }
                let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)
                sendHold.release()
                try await startupTestJoin(flush)

                let expected = testCase.failure == nil ? before + queued : before
                XCTAssertEqual(fixture.claude.sentMessages.count, testCase.failure == nil ? 2 : 1, testCase.label)
                XCTAssertEqual(fixture.session.activeNonCodexTurnTokenAccumulator?.estimatedUserInputTokens, expected, testCase.label)

                let runtime = try fixture.runtime()
                try await fixture.awaitNextPublication {
                    for turnID in fixture.claude.sentTurnIDs {
                        await fixture.answer(turnID, with: "answer", on: runtime)
                    }
                }
                let saved = fixture.session.providerTokenUsageByTurn.map(\.estimatedUserInputTokens)
                XCTAssertEqual(saved.reduce(0, +), expected, testCase.label)
            }
        }

        // MARK: - Unsent steers

        /// A steer that isn't sent comes back whole: its text, as it was typed, goes above what was
        /// typed since, its image and tagged file come back ahead of a file staged since, and its
        /// row and token estimate go. This holds for text with files and for files only, in a
        /// background tab and in a visible one, whether the limit passes, the process refuses the
        /// send, or Stop comes first.
        func testUnsentSteerComesBackWholeAboveWhatWasTypedSince() async throws {
            enum Path {
                case limit, refusedSend, stop
            }
            let cases: [(label: String, path: Path, visible: Bool, text: String)] = [
                ("the limit, background tab, text and files", .limit, false, "steer"),
                ("the limit, visible tab, files only", .limit, true, ""),
                ("a refused send, background tab, files only", .refusedSend, false, ""),
                ("a refused send, visible tab, text and files", .refusedSend, true, "steer"),
                ("Stop, background tab, indented text and files", .stop, false, "  indented steer"),
                ("Stop, visible tab, files only", .stop, true, "")
            ]
            for testCase in cases {
                let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: testCase.path == .limit ? 0.2 : nil)
                if testCase.visible {
                    fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                }
                let sendHold = try await fixture.sendFirstMessageHoldingLaterSends(
                    steeringSupport: testCase.path == .limit ? .undetermined : .duringReply
                ).sendHold
                if testCase.path == .refusedSend {
                    fixture.claude.failingSends = [.processNotRunning]
                }
                let image = AgentImageAttachment(source: .url("https://example.invalid/steer.png"))
                let file = AgentTaggedFileAttachment(relativePath: "Sources/Steer.swift", displayName: "Steer.swift")
                fixture.session.pendingImageAttachments = [image]
                fixture.session.pendingTaggedFileAttachments = [file]

                let submission = fixture.viewModel.submitUserTurn(
                    text: testCase.text,
                    tabID: fixture.tabID,
                    rawDraftText: testCase.text
                )
                XCTAssertEqual(submission, .submitted, testCase.label)
                let steerRow = try XCTUnwrap(fixture.userRowIDs.last, testCase.label)
                fixture.type("typed since")
                let stagedSince = AgentTaggedFileAttachment(relativePath: "Sources/Since.swift", displayName: "Since.swift")
                fixture.session.pendingTaggedFileAttachments = [stagedSince]
                let firstRestoration = fixture.restorations.count

                switch testCase.path {
                case .limit:
                    break
                case .refusedSend:
                    try await startupTestEventually { sendHold.isWaiting }
                    sendHold.release()
                case .stop:
                    try await startupTestEventually { sendHold.isWaiting }
                    let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)
                    let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                    fixture.cleanup.join(stop)
                    try await startupTestEventually { !fixture.session.runState.isActive }
                    sendHold.release()
                    try await startupTestJoin(stop)
                    try await startupTestJoin(flush)
                }
                try await startupTestEventually { !fixture.session.pendingImageAttachments.isEmpty }

                let expected = testCase.text.isEmpty ? "typed since" : "\(testCase.text)\ntyped since"
                XCTAssertEqual(fixture.draftText, expected, testCase.label)
                XCTAssertEqual(fixture.restorations.count - firstRestoration, testCase.visible ? 1 : 0, testCase.label)
                if testCase.visible {
                    let shown = fixture.visibleDraftText(typed: "typed since", restorationsFrom: firstRestoration)
                    XCTAssertEqual(shown, expected, testCase.label)
                }
                XCTAssertEqual(fixture.session.pendingImageAttachments, [image], testCase.label)
                XCTAssertEqual(fixture.session.pendingTaggedFileAttachments, [file, stagedSince], testCase.label)
                fixture.expectWithdrawn(steerRow, testCase.label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
            }
        }

        /// Stop overtakes the steer B while it's being sent, with C queued behind it. When B's write
        /// hasn't begun, both come back at once. When it has, C comes back at once and B a moment
        /// later, when its send reports that it wrote nothing. Either way B ends up above C, above
        /// what was typed since, each of them once. That holds in a background tab and in a visible
        /// one, also when its editor receives only the last restoration, or leaves the tab with the
        /// older text before it receives one.
        func testStopReturnsTheQueuedAndTheOvertakenSteerInOrder() async throws {
            enum Editor {
                case background, receivesEach, receivesOnlyTheLast, leavesBeforeTheFirst
            }
            let cases: [(editor: Editor, writeHasBegun: Bool)] = [
                (.background, true),
                (.receivesEach, true),
                (.receivesOnlyTheLast, true),
                (.leavesBeforeTheFirst, true),
                (.background, false),
                (.receivesEach, false)
            ]
            for (editor, writeHasBegun) in cases {
                let label = "editor \(editor), B's write \(writeHasBegun ? "has" : "hasn't") begun"
                let fixture = makeFixture()
                if editor != .background {
                    fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                }
                var sendHold = try await fixture.sendFirstMessageHoldingLaterSends(
                    steeringSupport: writeHasBegun ? .duringReply : .interruptOnly
                ).sendHold
                if !writeHasBegun {
                    // B waits here before it interrupts the reply.
                    sendHold = StartupTestHeldGate()
                    fixture.cleanup.heldGates.append(sendHold)
                    fixture.claude.turnInFlightHold = sendHold
                }
                let (rowB, flush) = try await fixture.submitSteerUntilItsSendHolds("B", at: sendHold)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "C", tabID: fixture.tabID), .submitted, label)
                let rowC = try XCTUnwrap(fixture.userRowIDs.last, label)
                fixture.type("typed since")
                let firstRestoration = fixture.restorations.count

                let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !fixture.session.runState.isActive }
                if editor == .leavesBeforeTheFirst {
                    // The departing editor stores what it still holds.
                    fixture.type("typed since")
                }
                sendHold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(flush)

                let restorations = editor == .background ? 0 : writeHasBegun ? 2 : 1
                XCTAssertEqual(fixture.restorations.count - firstRestoration, restorations, label)
                XCTAssertEqual(fixture.draftText, "B\nC\ntyped since", label)
                switch editor {
                case .background:
                    break
                case .receivesEach:
                    let shown = fixture.visibleDraftText(typed: "typed since", restorationsFrom: firstRestoration)
                    XCTAssertEqual(shown, "B\nC\ntyped since", label)
                case .receivesOnlyTheLast:
                    let shown = fixture.visibleDraftText(
                        typed: "typed since, and more",
                        restorationsFrom: firstRestoration,
                        onlyLast: true
                    )
                    XCTAssertEqual(shown, "B\nC\ntyped since, and more", label)
                case .leavesBeforeTheFirst:
                    let shown = fixture.viewModel.mergeDraftForEditor(tabID: fixture.tabID, editorText: nil)
                    XCTAssertEqual(shown, "B\nC\ntyped since", label)
                    let shownAfterTheEvents = fixture.visibleDraftText(typed: shown, restorationsFrom: firstRestoration)
                    XCTAssertEqual(shownAfterTheEvents, "B\nC\ntyped since", label)
                }
                fixture.expectWithdrawn(rowB, label)
                fixture.expectWithdrawn(rowC, label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, label)
            }
        }

        /// Stop returns C with the workflow it was sent with, and B comes back a moment later. The
        /// message box then holds two messages, so C's workflow is taken off again, unless the user
        /// has chosen one since.
        func testSteerReturnedLateTakesOffTheWorkflowOfTheOneReturnedBefore() async throws {
            for choosesSince in [false, true] {
                let fixture = makeFixture()
                fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                let sendHold = try await fixture.sendFirstMessageHoldingLaterSends().sendHold
                let (_, flush) = try await fixture.submitSteerUntilItsSendHolds("B", at: sendHold)
                let sent = AgentWorkflow.build.definition
                fixture.viewModel.selectWorkflow(sent)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "C", tabID: fixture.tabID), .submitted)

                let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !fixture.session.runState.isActive }
                XCTAssertEqual(fixture.session.selectedWorkflow?.id, sent.id)
                let chosenSince = AgentWorkflow.review.definition
                if choosesSince {
                    fixture.viewModel.selectWorkflow(chosenSince)
                }
                sendHold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(flush)

                XCTAssertEqual(fixture.draftText, "B\nC")
                let expected = choosesSince ? chosenSince.id : nil
                XCTAssertEqual(fixture.session.selectedWorkflow?.id, expected)
                XCTAssertEqual(fixture.viewModel.selectedWorkflow?.id, expected)
            }
        }

        /// A part of the answer comes after the steer B. Stop overtakes B's write, the user sends the next
        /// message, and only then does B come back. The old answer stays ahead of the next request, also
        /// when the chat is opened again, and `agent_run` gets only the new answer. This holds when a long
        /// chat has condensed every turn before B, and when none is condensed.
        func testLateReturnKeepsTheOldAnswerAheadOfTheNextRequest() async throws {
            for exchanges in [30, 0] {
                let label = "\(exchanges) earlier exchanges"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                let session = fixture.session
                let registration = try await fixture.activateMCPControl()
                let service = AgentSessionDataService.shared
                let savedChat = saveChatToDisk(of: viewModel, workspaceName: "Late return")
                session.onSourceItemsChanged = { [weak viewModel] session, _ in
                    viewModel?.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
                }
                for number in 0 ..< exchanges {
                    session.appendItem(.user("question \(number)"))
                    session.appendItem(.assistant("reply \(number)"))
                }
                fixture.claude.steeringSupport = .duringReply
                _ = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let preparationHold = StartupTestHeldGate()
                let sendHold = StartupTestHeldGate()
                fixture.cleanup.heldGates += [preparationHold, sendHold]
                viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }
                XCTAssertEqual(viewModel.submitUserTurn(text: "steer B", tabID: fixture.tabID), .submitted)
                let rowB = try XCTUnwrap(fixture.userRowIDs.last)
                try await startupTestEventually { preparationHold.isWaiting }
                try await fixture.runtime().emit(Self.content("old answer"))
                try await startupTestEventually { fixture.assistantTexts.last == "old answer" }
                fixture.claude.sendHold = sendHold
                preparationHold.release()
                try await startupTestEventually { sendHold.isWaiting }
                fixture.claude.sendHold = nil
                let flush = try XCTUnwrap(session.claudeSteeringFlush?.task)
                for steer in ["steer C", "steer D", "steer E"] {
                    let delivery = try await viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: steer,
                        allowStartingRun: false
                    )
                    XCTAssertEqual(delivery, .queuedClaudeInterrupt)
                }

                let stop = Task { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !session.runState.isActive }
                let next = try fixture.submit("next message")
                let fullTurns = session.transcript.turns.filter { $0.retentionTier == .full }
                XCTAssertEqual(fullTurns.first?.id == rowB, exchanges == 30, "\(label): the turns before B are condensed")
                XCTAssertEqual(fullTurns.suffix(2).map(\.request?.text), ["steer B", "next message"], label)
                sendHold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(flush)
                try await startupTestJoin(next.task)
                try await startupTestEventually { fixture.claude.sentMessages.count == 2 }
                try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(session.runID))
                let nextTurn = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
                let runtime = try fixture.runtime()
                try await fixture.awaitNextPublication {
                    await fixture.answer(nextTurn, with: "new answer", on: runtime)
                }
                await viewModel.flushSave(for: fixture.tabID)

                XCTAssertEqual(fixture.draftText, "steer B", label)
                let result = await AgentRunSessionStore.snapshot(for: registration)
                XCTAssertEqual(result?.status, .completed, label)
                XCTAssertEqual(result?.latestAssistantPreview, "new answer", label)
                let reopened = try await service.loadAgentSession(from: XCTUnwrap(savedChat.file))
                for (place, transcript) in try [
                    ("\(label): the chat", session.transcript),
                    ("\(label): the reopened chat", XCTUnwrap(reopened.transcript))
                ] {
                    let rows = transcript.turns.flatMap { turn in
                        (turn.request.map { [$0.text] } ?? [])
                            + turn.allActivities.filter { $0.itemKind == .assistant }.map(\.text)
                    }
                    XCTAssertEqual(rows.suffix(4), ["first message", "old answer", "next message", "new answer"], place)
                    XCTAssertEqual(rows.count, 2 * exchanges + 4, place)
                }
            }
        }

        /// Follow-ups queue while an approval is open, and a steer sent after it waits. A run that ends
        /// without delivering them returns all of them at once, in the order they were sent, above what
        /// was typed since.
        func testFollowUpsAndASteerComeBackInTheOrderTheyWereSent() async throws {
            enum Ending: CaseIterable {
                case stop, checkoutChange, processExit
            }
            for ending in Ending.allCases {
                let label = "\(ending)"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                fixture.claude.steeringSupport = .undetermined
                _ = try await fixture.sendHostTurn("first message")
                let runtime = try fixture.runtime()
                await runtime.emit(.approvalRequest(startupTestClaudeApprovalRequest(id: "approval")))
                try await startupTestEventually { fixture.session.runState == .waitingForApproval }
                for text in ["follow-up 1", "follow-up 2"] {
                    XCTAssertEqual(viewModel.submitUserTurn(text: text, tabID: fixture.tabID), .submitted, label)
                }
                await runtime.emit(.approvalCancelled(requestID: "approval"))
                try await startupTestEventually { fixture.session.runState == .running }
                fixture.claude.reportsTurnInFlight = true
                // The steer waits here for Claude Code to say how it takes one.
                let supportHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(supportHold)
                fixture.claude.steeringSupportHold = supportHold
                XCTAssertEqual(viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, label)
                try await startupTestEventually { supportHold.isWaiting }
                fixture.type("typed since")
                let firstRestoration = fixture.restorations.count

                switch ending {
                case .stop:
                    try await startupTestSettle(on: fixture) { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                case .checkoutChange:
                    try await startupTestSettle(on: fixture) {
                        await viewModel.test_cancelAgentRunForExecutionLocationChange(tabID: fixture.tabID)
                    }
                case .processExit:
                    try await fixture.awaitNextPublication(ending: .failed) { await runtime.finishEventStream() }
                }

                let expected = "follow-up 1\nfollow-up 2\nsteer\ntyped since"
                XCTAssertEqual(fixture.restorations.count - firstRestoration, 1, label)
                XCTAssertEqual(fixture.draftText, expected, label)
                let shown = fixture.visibleDraftText(typed: "typed since", restorationsFrom: firstRestoration)
                XCTAssertEqual(shown, expected, label)
                XCTAssertEqual(fixture.session.pendingInstructions.count, 0, label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, label)
            }
        }

        /// Messages come back in two chats, and the editor receives one update for both. That update is
        /// about the chat on screen, whichever return came last, and it brings that chat's message
        /// back above its newer typing. The other chat shows its own message when it opens. One of
        /// the chats runs an ACP agent.
        func testReturnInABackgroundChatLeavesTheVisibleOneAlone() async throws {
            for (visibleIsACP, visibleReturnsFirst) in [(true, true), (true, false), (false, true), (false, false)] {
                let label = "\(visibleIsACP ? "ACP" : "Claude") chat visible, returns \(visibleReturnsFirst ? "first" : "last")"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                fixture.claude.steeringSupport = .undetermined
                _ = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                XCTAssertEqual(viewModel.submitUserTurn(text: "Claude steer", tabID: fixture.tabID), .submitted, label)
                let acpChat = startupTestCodexSession()
                acpChat.selectedAgent = .openCode
                acpChat.runState = .running
                acpChat.startupTestQueueFollowUp("ACP message")
                viewModel.test_installLiveSession(acpChat)
                let visible = visibleIsACP ? acpChat.tabID : fixture.tabID
                let background = visibleIsACP ? fixture.tabID : acpChat.tabID
                viewModel.test_setCurrentTabIDOverride(visible)
                viewModel.storeEditorDraftText(for: visible, "typed since")

                for returnsACP in visibleIsACP == visibleReturnsFirst ? [true, false] : [false, true] {
                    if returnsACP {
                        await viewModel.test_cancelAgentRunForExecutionLocationChange(tabID: acpChat.tabID)
                    } else {
                        await viewModel.cancelAgentRun(tabID: fixture.tabID)
                    }
                }

                XCTAssertEqual(fixture.restorations.map(\.tabID), [visible], label)
                let shown = viewModel.mergeDraftForEditor(tabID: visible, editorText: "typed since")
                XCTAssertEqual(shown, "\(visibleIsACP ? "ACP message" : "Claude steer")\ntyped since", label)
                XCTAssertEqual(
                    viewModel.mergeDraftForEditor(tabID: background, editorText: nil),
                    visibleIsACP ? "Claude steer" : "ACP message",
                    label
                )
            }
        }

        /// A steer that comes back by itself brings back the workflow it was sent with, so sending
        /// it again sends the same text. A choice made since stays, also when it was to use none. Two
        /// steers that come back together bring back none, because it belonged to one of them.
        func testReturnedSteerBringsBackItsWorkflow() async throws {
            enum Since {
                case nothing, anotherChoice, noWorkflow, anotherSteer
            }
            let sent = AgentWorkflow.build.definition
            let chosenSince = AgentWorkflow.review.definition
            let cases: [(label: String, since: Since, expected: String?)] = [
                ("nothing since", .nothing, sent.id),
                ("another workflow chosen since", .anotherChoice, chosenSince.id),
                ("a workflow chosen since and removed again", .noWorkflow, nil),
                ("another steer sent since", .anotherSteer, nil)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                // The steers wait in the queue for Claude Code to say how it takes one.
                let sendHold = try await fixture.sendFirstMessageHoldingLaterSends(steeringSupport: .undetermined).sendHold
                fixture.viewModel.selectWorkflow(sent)
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                let sentText = try XCTUnwrap(fixture.session.pendingClaudeSteeringInstructions.first?.providerText, testCase.label)
                XCTAssertNotEqual(sentText, "steer", testCase.label)
                XCTAssertNil(fixture.session.selectedWorkflow, testCase.label)
                switch testCase.since {
                case .nothing:
                    break
                case .anotherChoice:
                    fixture.viewModel.selectWorkflow(chosenSince)
                case .noWorkflow:
                    fixture.viewModel.selectWorkflow(chosenSince)
                    fixture.viewModel.selectWorkflow(nil)
                case .anotherSteer:
                    XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "another", tabID: fixture.tabID), .submitted, testCase.label)
                }

                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)

                XCTAssertEqual(fixture.session.selectedWorkflow?.id, testCase.expected, testCase.label)
                XCTAssertEqual(fixture.viewModel.selectedWorkflow?.id, testCase.expected, testCase.label)
                guard testCase.since == .nothing else { continue }
                sendHold.release()
                _ = try await fixture.sendHostTurn(fixture.draftText)
                let resent = try XCTUnwrap(fixture.claude.sentMessages.last, testCase.label)
                XCTAssertTrue(resent.contains(sentText), resent)
            }
        }

        /// Stop returns a typed steer to the message box, which isn't saved. The chat keeps the
        /// steer's text and file names, marked as not sent, when it's saved and opened again. The
        /// run's result and the text that recounts the chat to Claude leave the copy out and keep the
        /// reply before it, and nothing sends the steer again.
        func testReopenedChatShowsAReturnedSteerAsNotSent() async throws {
            let fixture = makeFixture()
            let viewModel = fixture.viewModel
            let registration = try await fixture.activateMCPControl()
            let service = AgentSessionDataService.shared
            let savedChat = saveChatToDisk(of: viewModel, workspaceName: "Unsent steer")
            fixture.claude.steeringSupport = .undetermined
            _ = try await fixture.sendHostTurn("first message")
            try await fixture.runtime().emit(Self.content("partial answer."))
            try await startupTestEventually { fixture.assistantTexts == ["partial answer."] }
            fixture.claude.reportsTurnInFlight = true
            fixture.session.pendingImageAttachments = [
                AgentImageAttachment(source: .localFile(path: "/images/screenshot.png"))
            ]
            fixture.session.pendingTaggedFileAttachments = [
                AgentTaggedFileAttachment(relativePath: "Sources/Steer.swift", displayName: "Steer.swift")
            ]
            XCTAssertEqual(viewModel.submitUserTurn(text: "waiting steer", tabID: fixture.tabID), .submitted)

            await viewModel.cancelAgentRun(tabID: fixture.tabID)
            await viewModel.flushSave(for: fixture.tabID)

            let result = await AgentRunSessionStore.snapshot(for: registration)
            XCTAssertEqual(result?.status, .cancelled)
            XCTAssertEqual(result?.latestAssistantPreview, "partial answer.")
            XCTAssertEqual(result?.statusText, "Run cancelled.")

            let reopened = try await service.loadAgentSession(from: XCTUnwrap(savedChat.file))
            let rows = reopened.workingSourceItems()
            XCTAssertEqual(rows.filter { $0.text.contains("waiting steer") }.map(\.text), [
                "This message wasn't sent:\nwaiting steer\nFiles: screenshot.png, Sources/Steer.swift"
            ])
            XCTAssertEqual(rows.filter { $0.kind == .user }.map(\.text), ["first message"])
            let transcript = try XCTUnwrap(reopened.transcript)
            let conclusion = transcript.turns.last?.conclusionActivityID
            XCTAssertEqual(rows.first { $0.id == conclusion }?.text, "partial answer.", "a condensed turn loses its reply")
            XCTAssertFalse(
                AgentTranscriptQualityRepair.terminalMetadataRepairNeeded(in: transcript),
                "the chat is rebuilt each time it's opened"
            )
            let accounts = try [
                ("the conversation replay", reopened.buildConversationHistory()),
                ("the handoff", AgentTranscriptIO.buildForkTranscriptXML(from: transcript)),
                (
                    "the rows of a forked chat",
                    AgentTranscriptIO.buildHandoffTranscriptItems(from: transcript, upToRowID: XCTUnwrap(rows.last?.id))
                        .map(\.text).joined(separator: "\n")
                )
            ]
            for (label, text) in accounts {
                XCTAssertTrue(text.contains("partial answer."), "\(label): \(text)")
                XCTAssertFalse(text.contains("waiting steer"), "\(label): \(text)")
            }

            _ = try await fixture.sendHostTurn("next message")
            XCTAssertEqual(fixture.claude.sentMessages.count, 2)
            XCTAssertFalse(fixture.claude.sentMessages.contains { $0.contains("waiting steer") })
        }

        /// The chat shows a steer as soon as it's typed. When it comes back unsent, its request goes from
        /// the chat, from the saved chat, and from the log that `agent_manage` returns, and only the
        /// marked copy stays. The other rows stay as they are, once each. The session refreshes its
        /// transcript after each change here, as one that the app opens does.
        func testReturnedSteersLeaveOnlyTheirMarkedCopies() async throws {
            let cases: [(label: String, steers: [String], byLimit: Bool)] = [
                ("Stop returns one", ["steer B"], false),
                ("Stop returns two", ["steer B", "steer C"], false),
                ("the limit returns one and the reply goes on", ["steer B"], true)
            ]
            for testCase in cases {
                let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: testCase.byLimit ? 0.2 : nil)
                let viewModel = fixture.viewModel
                _ = try await fixture.activateMCPControl()
                fixture.session.onSourceItemsChanged = { [weak viewModel] session, _ in
                    viewModel?.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
                }
                var workspace = WorkspaceModel(name: "Returned steers", repoPaths: [])
                workspace.customStoragePath = storageRoot
                viewModel.test_setPersistenceWorkspace(workspace)
                let savedFile = storageRoot.appendingPathComponent("chat.json")
                var saved: AgentSession?
                viewModel.test_setAgentSessionSaver { session, _, _ in
                    await MainActor.run { saved = session }
                    return savedFile
                }
                fixture.claude.steeringSupport = .undetermined
                let firstTurn = try await fixture.sendHostTurn("first message")
                let runtime = try fixture.runtime()
                await runtime.emit(Self.content("partial answer."))
                try await startupTestEventually { fixture.assistantTexts == ["partial answer."] }
                fixture.claude.reportsTurnInFlight = true
                for steer in testCase.steers {
                    XCTAssertEqual(viewModel.submitUserTurn(text: steer, tabID: fixture.tabID), .submitted, testCase.label)
                }
                XCTAssertEqual(
                    fixture.session.transcript.turns.compactMap(\.request?.text),
                    ["first message"] + testCase.steers,
                    testCase.label
                )

                if testCase.byLimit {
                    await runtime.emit(Self.content(" It goes on."))
                    try await startupTestEventually { fixture.draftText == testCase.steers[0] }
                    try await fixture.awaitNextPublication {
                        await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: .completed))
                    }
                } else {
                    await viewModel.cancelAgentRun(tabID: fixture.tabID)
                }
                await viewModel.flushSave(for: fixture.tabID)

                let copies = testCase.steers.map { "This message wasn't sent:\n\($0)" }
                let savedTranscript = try XCTUnwrap(saved?.transcript, testCase.label)
                for (place, transcript) in [("the chat", fixture.session.transcript), ("the saved chat", savedTranscript)] {
                    let label = "\(testCase.label): \(place)"
                    let rows = transcript.turns.flatMap(\.allActivities)
                    XCTAssertEqual(transcript.turns.compactMap(\.request?.text), ["first message"], label)
                    XCTAssertEqual(rows.filter { $0.itemKind == .system }.map(\.text), copies, label)
                    XCTAssertEqual(
                        rows.filter { $0.itemKind == .assistant }.map(\.text).joined(),
                        testCase.byLimit ? "partial answer. It goes on." : "partial answer.",
                        label
                    )
                }
                let log = AgentTranscriptIO.buildSpartanLogXML(from: fixture.session.transcript)
                XCTAssertTrue(log.contains("first message") && log.contains("partial answer."), "\(testCase.label): \(log)")
                for steer in testCase.steers {
                    XCTAssertFalse(log.contains(steer), "\(testCase.label): \(log)")
                }
            }
        }

        /// In a long chat, the turn that a waiting steer began can be condensed before Stop returns the
        /// steer. Its request goes all the same, wherever the chat is shown, saved, or exported. What the
        /// running reply added to that turn stays, once. A turn with nothing to count has a summary line
        /// that quotes its request, and that line goes too.
        func testReturnedSteersLeaveNoRequestInACondensedTurn() async throws {
            // How many rows the summary of B's turn counts besides an answer, or nil when the turn goes.
            let cases: [(label: String, rowAfterB: AgentChatItem?, countInSummary: Int?)] = [
                ("nothing after B", nil, nil),
                ("a part of the answer after B", .assistant("part one"), 0),
                ("only reasoning after B", .thinking("considering"), 1)
            ]
            let service = AgentSessionDataService.shared
            for testCase in cases {
                let label = testCase.label
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                let session = fixture.session
                _ = try await fixture.activateMCPControl()
                let savedChat = saveChatToDisk(of: viewModel, workspaceName: "Condensed steers")
                session.onSourceItemsChanged = { [weak viewModel] session, _ in
                    viewModel?.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
                }
                for number in 1 ... 32 {
                    session.appendItem(.user("question \(number)"))
                    session.appendItem(.assistant("reply \(number)"))
                }
                _ = try await fixture.sendFirstMessageHoldingLaterSends(steeringSupport: .interruptOnly)
                // B waits here before its write, while the reply goes on.
                let sendHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(sendHold)
                fixture.claude.turnInFlightHold = sendHold
                let (rowB, flush) = try await fixture.submitSteerUntilItsSendHolds("steer B", at: sendHold)
                if let row = testCase.rowAfterB {
                    session.appendItem(row)
                }
                XCTAssertEqual(viewModel.submitUserTurn(text: "steer C", tabID: fixture.tabID), .submitted, label)
                try await fixture.runtime().emit(Self.content("the answer"))
                try await startupTestEventually { fixture.assistantTexts.contains("the answer") }
                XCTAssertEqual(viewModel.submitUserTurn(text: "steer D", tabID: fixture.tabID), .submitted, label)
                let turnB = try XCTUnwrap(session.transcript.turns.first { $0.request?.id == rowB }, label)
                XCTAssertNotEqual(turnB.retentionTier, .full, "\(label): B's turn has to be condensed before Stop")
                let quotesB = turnB.summary?.middleSummaryText?.contains("steer B") == true
                XCTAssertEqual(quotesB, testCase.rowAfterB?.kind == .thinking, "\(label): B's summary line before Stop")

                let stop = Task { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !session.runState.isActive }
                sendHold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(flush)
                await viewModel.flushSave(for: fixture.tabID)
                let reopened = try await service.loadAgentSession(from: XCTUnwrap(savedChat.file, label))
                await viewModel.stageResumeRecoveryHandoffIfNeeded(for: session)

                let steers = ["steer B", "steer C", "steer D"]
                let copies = steers.map { "This message wasn't sent:\n\($0)" }
                let answers = (testCase.rowAfterB?.kind == .assistant ? ["part one"] : []) + ["the answer"]
                let requests = (1 ... 32).map { "question \($0)" } + ["first message"]
                for (place, transcript) in try [
                    ("the chat", session.transcript),
                    ("the reopened chat", XCTUnwrap(reopened.transcript, label))
                ] {
                    let rows = transcript.turns.flatMap(\.allActivities)
                    XCTAssertEqual(transcript.turns.compactMap(\.request?.text), requests, "\(label): \(place)")
                    let leftOfB = transcript.turns.first { $0.id == turnB.id }
                    XCTAssertEqual(leftOfB?.summary?.compactedActivityCount, testCase.countInSummary, "\(label): \(place)")
                    XCTAssertNil(leftOfB?.summary?.middleSummaryText, "\(label): \(place)")
                    XCTAssertEqual(rows.filter(\.isUnsentMessageNote).map(\.text).sorted(), copies, "\(label): \(place)")
                    XCTAssertEqual(
                        rows.filter { $0.itemKind == .assistant }.map(\.text).filter { !$0.hasPrefix("reply ") },
                        answers,
                        "\(label): \(place)"
                    )
                }
                let shown = session.baseTranscriptProjection.workingRows.map(\.text)
                XCTAssertEqual(shown.filter { row in steers.contains { row.contains($0) } }.sorted(), copies, "\(label): on screen")
                for (place, text) in try [
                    ("the log", AgentTranscriptIO.buildSpartanLogXML(from: session.transcript)),
                    ("the handoff", XCTUnwrap(session.pendingHandoff.payload, label))
                ] {
                    XCTAssertFalse(steers.contains { text.contains($0) }, "\(label): \(place): \(text.suffix(900))")
                    for answer in answers {
                        XCTAssertEqual(text.components(separatedBy: answer).count - 1, 1, "\(label): \(place): \(answer)")
                    }
                }
            }
        }

        /// Codex can have accepted a message whose row it removes when it's stopped, so the removal that
        /// every provider shares keeps the message's request in the chat.
        func testRemovingARowKeepsItsRequestInTheChat() {
            let fixture = makeFixture()
            let session = fixture.session
            session.appendItem(.user("first message"))
            session.appendItem(.user("accepted message"))
            fixture.viewModel.refreshDerivedTranscriptState(for: session)

            XCTAssertEqual(session.removeItem(at: 1)?.text, "accepted message")
            fixture.viewModel.refreshDerivedTranscriptState(for: session)

            XCTAssertEqual(session.transcript.turns.compactMap(\.request?.text), ["first message", "accepted message"])
        }

        /// A steer that came back unsent and is then sent again shows one row, not two.
        func testReturnedSteerSentAgainShowsOneRow() async throws {
            let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: 0.2)
            fixture.claude.steeringSupport = .undetermined
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { fixture.draftText == "steer" }
            try await fixture.awaitNextPublication {
                await fixture.answer(firstTurn, with: "first answer", on: runtime)
            }

            _ = try await fixture.sendHostTurn("steer")

            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user && $0.text == "steer" }.count, 1)
        }

        /// A steer that comes back unsent after its tab moved to another conversation writes
        /// nothing there: not when another session took the tab, and not when the same session
        /// shows another conversation. A change of execution location keeps the conversation, so
        /// the steer comes back.
        func testUnsentSteerComesBackOnlyToTheConversationItWasSentIn() async throws {
            enum Change {
                case otherSession, otherConversation, executionLocation
            }
            let cases: [(label: String, change: Change)] = [
                ("another session took the tab", .otherSession),
                ("the session shows another conversation", .otherConversation),
                ("the execution location changed", .executionLocation)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                let sendHold = try await fixture.sendFirstMessageHoldingLaterSends().sendHold
                // The process refuses the write, so nothing is written for the steer.
                fixture.claude.failingSends = [.processNotRunning]
                let image = AgentImageAttachment(source: .url("https://example.invalid/steer.png"))
                fixture.session.pendingImageAttachments = [image]
                let flush = try await fixture.submitSteerUntilItsSendHolds("steer", at: sendHold).flush
                let firstRestoration = fixture.restorations.count

                switch testCase.change {
                case .otherSession:
                    let replacement = startupTestCodexSession(tabID: fixture.tabID)
                    replacement.selectedAgent = .claudeCode
                    fixture.viewModel.test_installLiveSession(replacement)
                    sendHold.release()
                    try await startupTestJoin(flush)
                    XCTAssertEqual(replacement.draftText, "", testCase.label)
                    XCTAssertEqual(replacement.pendingImageAttachments, [], testCase.label)
                    XCTAssertTrue(replacement.items.isEmpty, testCase.label)
                    XCTAssertEqual(fixture.restorations.count, firstRestoration, testCase.label)
                    // Teardown stops the run of the session the test started.
                    fixture.viewModel.test_installLiveSession(fixture.session)
                case .otherConversation:
                    XCTAssertNotNil(
                        fixture.viewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: fixture.session),
                        testCase.label
                    )
                    sendHold.release()
                    try await startupTestJoin(flush)
                    XCTAssertEqual(fixture.draftText, "", testCase.label)
                    XCTAssertEqual(fixture.session.pendingImageAttachments, [], testCase.label)
                    XCTAssertEqual(fixture.restorations.count, firstRestoration, testCase.label)
                case .executionLocation:
                    let change = Task {
                        await fixture.viewModel.test_cancelAgentRunForExecutionLocationChange(tabID: fixture.tabID)
                    }
                    fixture.cleanup.join(change)
                    try await startupTestEventually { !fixture.session.runState.isActive }
                    sendHold.release()
                    try await startupTestJoin(change)
                    try await startupTestJoin(flush)
                    XCTAssertEqual(fixture.draftText, "steer", testCase.label)
                    XCTAssertEqual(fixture.session.pendingImageAttachments, [image], testCase.label)
                }
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
            }
        }

        /// A steer sent through `agent_run` that was accepted and then not sent stays out of the
        /// message box, and its row and estimate go. The run keeps the first message's outcome and
        /// answer, and the result it publishes tells the caller the message wasn't delivered and
        /// why: after the limit, with one error row worded for `agent_run` that doesn't hide the
        /// answer before it; when the process exits after the answer; and after Stop, with no row.
        /// When the run ends before the steer's flush starts, the dispatch is refused as well.
        func testAgentRunSteerThatIsNotSentStaysOutOfTheMessageBoxAndIsReported() async throws {
            enum Path {
                case refusedFlush, limit, streamEnds, stop
            }
            let cases: [(label: String, path: Path)] = [
                ("a refused flush", .refusedFlush),
                ("the limit", .limit),
                ("the process exits after the answer", .streamEnds),
                ("Stop", .stop)
            ]
            for testCase in cases {
                let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: testCase.path == .limit ? 0.2 : nil)
                fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = .undetermined
                let firstTurn = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let runtime = try fixture.runtime()
                // The steer waits here for Claude Code to say how it takes one.
                let supportHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(supportHold)
                fixture.claude.steeringSupportHold = supportHold
                fixture.type("typed since")
                let estimatesBefore = fixture.session.pendingNonCodexUserInputTokenQueue
                if testCase.path == .refusedFlush {
                    // The run ends on its answer, because the process exits, before the flush starts.
                    fixture.viewModel.test_afterMCPDispatchSubmission = {
                        await fixture.answer(firstTurn, with: "first answer", on: runtime)
                        await runtime.finishEventStream()
                        try? await startupTestEventually(seconds: 15) {
                            !fixture.session.runState.isActive && !fixture.session.terminalCommitInProgress
                        }
                    }
                }

                switch testCase.path {
                case .refusedFlush:
                    do {
                        _ = try await fixture.viewModel.mcpDispatchInstruction(
                            sessionID: fixture.sessionID,
                            text: "agent steer",
                            allowStartingRun: false
                        )
                        XCTFail("\(testCase.label): the steer was accepted")
                    } catch {}
                case .limit:
                    let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "agent steer",
                        allowStartingRun: false
                    )
                    XCTAssertEqual(delivery, .queuedClaudeInterrupt, testCase.label)
                    try await startupTestEventually { supportHold.isWaiting }
                    try await fixture.awaitNextPublication {
                        await fixture.answer(firstTurn, with: "first answer", on: runtime)
                        try? await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
                        supportHold.release()
                    }
                case .streamEnds:
                    // The answer arrives before the steer, so the steer's row comes after it.
                    await runtime.emit(.stream(AIStreamResult(type: "final_content", text: "first answer")))
                    try await startupTestEventually { fixture.assistantTexts == ["first answer"] }
                    let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "agent steer",
                        allowStartingRun: false
                    )
                    XCTAssertEqual(delivery, .queuedClaudeInterrupt, testCase.label)
                    try await startupTestEventually { supportHold.isWaiting }
                    await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: .completed))
                    try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
                    try await fixture.awaitNextPublication {
                        await runtime.finishEventStream()
                    }
                case .stop:
                    let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "agent steer",
                        allowStartingRun: false
                    )
                    XCTAssertEqual(delivery, .queuedClaudeInterrupt, testCase.label)
                    try await startupTestEventually { supportHold.isWaiting }
                    let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                    fixture.cleanup.join(stop)
                    try await startupTestJoin(stop)
                }

                XCTAssertEqual(fixture.draftText, "typed since", testCase.label)
                XCTAssertEqual(fixture.restorations.count, 0, testCase.label)
                XCTAssertFalse(fixture.session.items.contains { $0.kind == .user && $0.text == "agent steer" }, testCase.label)
                XCTAssertEqual(fixture.session.pendingNonCodexUserInputTokenQueue, estimatesBefore, testCase.label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
                let snapshot = try XCTUnwrap(fixture.viewModel.mcpSnapshot(for: fixture.session), testCase.label)
                switch testCase.path {
                case .refusedFlush, .streamEnds:
                    let note = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
                    XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed], testCase.label)
                    let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, testCase.label)
                    XCTAssertEqual(published.status, .completed, testCase.label)
                    XCTAssertEqual(published.statusText, note, testCase.label)
                    XCTAssertEqual(published.latestAssistantPreview, "first answer", testCase.label)
                    XCTAssertEqual(snapshot.statusText, note, testCase.label)
                    XCTAssertEqual(fixture.errorTexts, [], testCase.label)
                case .limit:
                    let note = AgentModeRunService.ClaudeUnsentSteerReason.timedOut.agentRunNote
                    XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed], testCase.label)
                    let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, testCase.label)
                    XCTAssertEqual(published.statusText, note, testCase.label)
                    XCTAssertEqual(published.latestAssistantPreview, "first answer", testCase.label)
                    XCTAssertEqual(snapshot.statusText, note, testCase.label)
                    XCTAssertEqual(fixture.errorTexts, [note], testCase.label)
                case .stop:
                    let note = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
                    XCTAssertEqual(publications.revisions.map(\.terminalState), [.cancelled], testCase.label)
                    let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, testCase.label)
                    XCTAssertEqual(published.statusText, "Run cancelled. \(note)", testCase.label)
                    XCTAssertEqual(fixture.errorTexts, [], testCase.label)
                }
            }
        }

        /// A follow-up sent through `agent_run` that never runs stays out of the message box, its row
        /// goes, and the result of the run that ended without it says it wasn't delivered. That also
        /// holds when it waited through the run of a follow-up queued before it.
        func testAgentRunFollowUpThatIsNotSentStaysOutOfTheMessageBoxAndIsReported() async throws {
            for waitsThroughAnotherRun in [false, true] {
                let label = waitsThroughAnotherRun ? "Stop during the next run" : "its own run fails"
                let fixture = makeFixture()
                let viewModel = fixture.viewModel
                let publications = StartupTestPublicationRecorder()
                publications.install(on: viewModel)
                try await fixture.activateMCPControl()
                let firstTurn = try await fixture.sendHostTurn("first message")
                let runtime = try fixture.runtime()
                // A run that waits for the user takes no steer, so these messages queue.
                fixture.session.runState = .waitingForQuestion
                if waitsThroughAnotherRun {
                    XCTAssertEqual(viewModel.submitUserTurn(text: "typed follow-up", tabID: fixture.tabID), .submitted, label)
                }
                let delivery = try await viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "agent follow-up",
                    allowStartingRun: false
                )
                XCTAssertEqual(delivery, .queuedFollowUp, label)
                fixture.session.runState = .running
                fixture.type("typed since")

                if waitsThroughAnotherRun {
                    await fixture.answer(firstTurn, with: "first answer", on: runtime)
                    try await startupTestEventually(seconds: 15) { fixture.claude.sentMessages.count == 2 }
                    try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
                    try await startupTestSettle(on: fixture) { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                } else {
                    try await fixture.awaitNextPublication(ending: .failed) {
                        await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: .failed))
                    }
                }

                let note = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
                let outcome = waitsThroughAnotherRun ? "Run cancelled." : "Run failed without additional error details."
                let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, label)
                XCTAssertEqual(published.statusText, "\(outcome) \(note)", label)
                XCTAssertEqual(fixture.draftText, "typed since", label)
                XCTAssertFalse(fixture.session.items.contains { $0.text.contains("agent follow-up") }, label)
                XCTAssertEqual(fixture.session.pendingInstructions.count, 0, label)
                XCTAssertFalse(fixture.claude.sentMessages.contains { $0.contains("agent follow-up") }, label)
            }
        }

        /// Stop comes while a steer sent through `agent_run` is being sent. The result the stopped run
        /// publishes says what is known by then: the steer wasn't delivered when its write hadn't
        /// begun, and may or may not have been when it had. The caller that waits gets that result,
        /// and a poll after the send has returned reads the same one.
        func testStoppedRunsResultSaysWhatHappenedToTheAgentRunSteerBeingSent() async throws {
            let notDelivered = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
            let uncertain = AgentModeRunService.uncertainAgentRunSteerNote
            let cases: [(label: String, steeringSupport: NativeAgentRuntimeSteeringSupport, writeHasBegun: Bool)] = [
                ("before it interrupts the reply", .interruptOnly, false),
                ("being written into the reply", .duringReply, true),
                ("being written after an interrupt", .interruptOnly, true)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let registration = try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = testCase.steeringSupport
                _ = try await fixture.sendHostTurn("first message")
                try await fixture.runtime().emit(Self.content("partial answer"))
                try await startupTestEventually { fixture.assistantTexts == ["partial answer"] }
                fixture.claude.reportsTurnInFlight = true
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                if testCase.writeHasBegun {
                    fixture.claude.sendHold = hold
                } else {
                    fixture.claude.turnInFlightHold = hold
                }
                let epoch = try XCTUnwrap(fixture.session.activeRunOwnership?.turnEpoch, testCase.label)
                _ = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "agent steer",
                    allowStartingRun: false
                )
                try await startupTestEventually { hold.isWaiting }
                let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)
                let waiter = Task { await Self.awaitResult(registration: registration, epoch: epoch) }

                // The send is still held when the run has stopped and its result is out.
                let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestJoin(stop)
                let waitedFor = await waiter.value
                let waited = try XCTUnwrap(waitedFor, testCase.label)
                XCTAssertEqual(waited.status, .cancelled, testCase.label)
                XCTAssertEqual(
                    waited.statusText,
                    "Run cancelled. \(testCase.writeHasBegun ? uncertain : notDelivered)",
                    testCase.label
                )
                if !testCase.writeHasBegun {
                    // The withdrawn row no longer stands between the result and the answer.
                    XCTAssertEqual(waited.latestAssistantPreview, "partial answer", testCase.label)
                }

                hold.release()
                try await startupTestJoin(flush)
                let polled = await AgentRunSessionStore.snapshot(for: registration)
                XCTAssertEqual(polled, waited, testCase.label)
                XCTAssertEqual(
                    fixture.viewModel.mcpSnapshot(for: fixture.session)?.statusText,
                    waited.statusText,
                    testCase.label
                )
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
                XCTAssertFalse(fixture.session.items.contains { $0.kind == .user && $0.text == "agent steer" }, testCase.label)
                XCTAssertEqual(fixture.draftText, "", testCase.label)
            }
        }

        /// The workspace is switched, or the tab is removed, while a steer sent through `agent_run`
        /// waits or is being sent. Both can end the steer's flush while the run still counts as
        /// active. The run's result says that the run ended first, not that it waits for an answer
        /// or that the send failed. Once the write has begun, it says that the delivery isn't known.
        func testTeardownReportsWhatHappenedToTheAgentRunSteer() async throws {
            enum Steer {
                case waiting, beforeItsWrite, beingWritten
            }
            let notDelivered = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
            let uncertain = AgentModeRunService.uncertainAgentRunSteerNote
            let cases: [(label: String, steer: Steer, removesTab: Bool, note: String)] = [
                ("switch, waiting", .waiting, false, notDelivered),
                ("switch, before its write", .beforeItsWrite, false, notDelivered),
                ("removed tab, waiting", .waiting, true, notDelivered),
                ("removed tab, before its write", .beforeItsWrite, true, notDelivered),
                ("removed tab, being written", .beingWritten, true, uncertain)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let registration = try await fixture.activateMCPControl()
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                _ = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                switch testCase.steer {
                case .waiting:
                    fixture.claude.steeringSupport = .undetermined
                case .beforeItsWrite:
                    fixture.claude.steeringSupport = .interruptOnly
                    fixture.claude.turnInFlightHold = hold
                case .beingWritten:
                    fixture.claude.steeringSupport = .duringReply
                    fixture.claude.sendHold = hold
                }
                let epoch = try XCTUnwrap(fixture.session.activeRunOwnership?.turnEpoch, testCase.label)
                _ = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "agent steer",
                    allowStartingRun: false
                )
                let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)
                if testCase.steer != .waiting {
                    try await startupTestEventually { !fixture.session.claudeSteersBeingSent.isEmpty && hold.isWaiting }
                }
                let waiter = Task { await Self.awaitResult(registration: registration, epoch: epoch) }

                if testCase.removesTab {
                    fixture.viewModel.test_setComposeTabRemovalTeardownObserver { _ in
                        // Another removed chat is torn down here. This one is no longer its tab's.
                        guard testCase.steer != .waiting else { return }
                        hold.release()
                        try? await startupTestJoin(flush)
                    }
                    _ = await fixture.viewModel.handleComposeTabsDidRemove(
                        [fixture.tabID],
                        reason: .close,
                        workspaceID: UUID()
                    )
                } else {
                    if testCase.steer != .waiting {
                        // Cancelled by itself first, so the send returns before the run ends.
                        flush.cancel()
                        hold.release()
                        try await startupTestJoin(flush)
                    }
                    _ = fixture.viewModel.test_prepareWorkspaceSwitchSessionDiscard(fixture.session)
                    // The switch stops another chat's run here.
                    try await startupTestJoin(flush)
                    await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                }

                let waitedFor = await waiter.value
                let waited = try XCTUnwrap(waitedFor, testCase.label)
                XCTAssertEqual(waited.status, .cancelled, testCase.label)
                XCTAssertEqual(waited.statusText, "Run cancelled. \(testCase.note)", testCase.label)
                XCTAssertEqual(fixture.errorTexts, [], testCase.label)
                XCTAssertEqual(
                    fixture.claude.sentMessages.count,
                    testCase.steer == .beingWritten ? 2 : 1,
                    testCase.label
                )
            }
        }

        /// A steer sent through `agent_run` comes back unsent, and its run completes with a follow-up
        /// queued. The caller that waits on that run gets the follow-up's result instead, so that
        /// result says the steer wasn't delivered. A later run that doesn't continue it says nothing.
        func testFollowUpsResultSaysThatAnEarlierAgentRunSteerWasNotDelivered() async throws {
            let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: 0.2)
            let registration = try await fixture.activateMCPControl()
            fixture.claude.steeringSupport = .undetermined
            let firstTurn = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            let runtime = try fixture.runtime()
            let epoch = try XCTUnwrap(fixture.session.activeRunOwnership?.turnEpoch)
            let note = AgentModeRunService.ClaudeUnsentSteerReason.timedOut.agentRunNote
            _ = try await fixture.viewModel.mcpDispatchInstruction(
                sessionID: fixture.sessionID,
                text: "agent steer",
                allowStartingRun: false
            )
            try await startupTestEventually { fixture.errorTexts == [note] && fixture.session.claudeSteeringFlush == nil }
            fixture.session.startupTestQueueFollowUp("follow-up")
            let waiter = Task { await Self.awaitResult(registration: registration, epoch: epoch) }

            await fixture.answer(firstTurn, with: "first answer", on: runtime)
            try await startupTestEventually(seconds: 15) { fixture.claude.sentMessages.count == 2 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            let followUpTurn = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
            try await fixture.awaitNextPublication {
                await fixture.answer(followUpTurn, with: "follow-up answer", on: runtime)
            }

            let waitedFor = await waiter.value
            let waited = try XCTUnwrap(waitedFor)
            XCTAssertEqual(waited.status, .completed)
            XCTAssertEqual(waited.statusText, note)
            let polled = await AgentRunSessionStore.snapshot(for: registration)
            XCTAssertEqual(polled, waited)

            _ = try await fixture.sendHostTurn("unrelated message")
            XCTAssertEqual(fixture.session.claudeUndeliveredAgentRunSteerNotes, [])
        }

        /// A run that continues an earlier one carries the note about a steer that wasn't delivered,
        /// and is stopped. The message sent next doesn't continue it. While that message waits to
        /// start, a waiting caller can tell that it's queued, and a Stop then reports nothing about
        /// the earlier steer.
        func testUnrelatedStartDoesNotCarryAnEarlierRunsUndeliveredSteer() async throws {
            enum Gap: CaseIterable {
                case preparingTheMessage
                /// The store has the new run's epoch, and the session doesn't have it yet.
                case installingItsEpoch
            }
            for gap in Gap.allCases {
                let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: 0.2)
                let viewModel = fixture.viewModel
                let registration = try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = .undetermined
                let firstTurn = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let note = AgentModeRunService.ClaudeUnsentSteerReason.timedOut.agentRunNote
                _ = try await viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "agent steer",
                    allowStartingRun: false
                )
                try await startupTestEventually { fixture.errorTexts == [note] && fixture.session.claudeSteeringFlush == nil }
                fixture.session.startupTestQueueFollowUp("follow-up")
                try await fixture.answer(firstTurn, with: "first answer", on: fixture.runtime())
                try await startupTestEventually(seconds: 15) { fixture.claude.sentMessages.count == 2 }
                try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
                await viewModel.cancelAgentRun(tabID: fixture.tabID)
                let stopped = await AgentRunSessionStore.snapshot(for: registration)
                XCTAssertEqual(stopped?.statusText, "Run cancelled. \(note)", "\(gap)")

                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                switch gap {
                case .preparingTheMessage:
                    viewModel.test_beforeStartMessageAugmentation = { _ in await hold.wait() }
                case .installingItsEpoch:
                    viewModel.test_setAfterMCPStoreEpochBegan { await hold.wait() }
                }
                let start = try fixture.submit("unrelated message")
                try await startupTestEventually { hold.isWaiting }
                let waiting = try XCTUnwrap(viewModel.mcpSnapshot(for: fixture.session), "\(gap)")
                XCTAssertTrue(waiting.isStartupPendingForMCPWait, "\(gap): \(waiting.statusText ?? "no status text")")

                let stop = Task { await viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !fixture.session.hasPendingStartup }
                hold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(start.task)
                let result = await AgentRunSessionStore.snapshot(for: registration)
                XCTAssertEqual(result?.status, .cancelled, "\(gap)")
                XCTAssertEqual(result?.statusText, "Run cancelled.", "\(gap)")
            }
        }

        /// A steer sent through `agent_run` is accepted before the run's waiters are woken. A flush
        /// that is already running can send it during that wake, and its caller still gets the
        /// acceptance, not a refusal.
        func testAgentRunSteerSentDuringTheWakeIsAccepted() async throws {
            let fixture = makeFixture()
            try await fixture.activateMCPControl()
            let sendHold = try await fixture.sendFirstMessageHoldingLaterSends().sendHold
            _ = try await fixture.submitSteerUntilItsSendHolds("typed steer", at: sendHold)
            fixture.viewModel.test_duringMCPDispatchWake = {
                sendHold.release()
                try? await startupTestEventually {
                    fixture.claude.sentMessages.count == 3 && fixture.session.claudeSteeringFlush == nil
                }
            }

            let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                sessionID: fixture.sessionID,
                text: "agent steer",
                allowStartingRun: false
            )

            XCTAssertEqual(delivery, .queuedClaudeInterrupt)
            XCTAssertEqual(fixture.claude.sentMessages.count, 3)
            XCTAssertTrue(fixture.claude.sentMessages[2].contains("agent steer"), fixture.claude.sentMessages[2])
            XCTAssertTrue(fixture.session.items.contains { $0.kind == .user && $0.text == "agent steer" })
            XCTAssertEqual(fixture.session.claudeUndeliveredAgentRunSteerNotes, [])
        }

        /// The first message reports an error and fails while a steer sent through `agent_run`
        /// waits, and then the steer can't be sent: the limit passes, or its process changes. The
        /// run fails on the first message's error, and the result it publishes gives that error and
        /// then the note, once.
        func testFailedRunReportsItsOwnErrorBeforeTheUndeliveredSteer() async throws {
            enum Path {
                case limit, targetLost
            }
            let cases: [(label: String, path: Path, note: String)] = [
                ("the limit", .limit, AgentModeRunService.ClaudeUnsentSteerReason.timedOut.agentRunNote),
                ("a lost target", .targetLost, AgentModeRunService.ClaudeUnsentSteerReason.targetLost.agentRunNote)
            ]
            for testCase in cases {
                let fixture = makeFixture(claudeSteeringDeliveryTimeoutSeconds: testCase.path == .limit ? 0.2 : nil)
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                try await fixture.activateMCPControl()
                fixture.claude.steeringSupport = testCase.path == .limit ? .undetermined : .duringReply
                let firstTurn = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let runtime = try fixture.runtime()
                // The steer waits here until the first message has failed.
                let steerHold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(steerHold)
                switch testCase.path {
                case .limit:
                    fixture.claude.steeringSupportHold = steerHold
                case .targetLost:
                    fixture.viewModel.test_beforeSteeringTextPreparation = { await steerHold.wait() }
                }

                let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                    sessionID: fixture.sessionID,
                    text: "agent steer",
                    allowStartingRun: false
                )
                XCTAssertEqual(delivery, .queuedClaudeInterrupt, testCase.label)
                try await startupTestEventually { steerHold.isWaiting }
                await runtime.emit(.error("The first message failed."))
                await runtime.emit(.turnsCompleted(turnIDs: [firstTurn], status: .failed))
                try await startupTestEventually { !fixture.session.claudeExpectedTurnIDs.contains(firstTurn) }
                if testCase.path == .targetLost {
                    fixture.session.permissionProfile = .providerOverride(.claude(.autoApproveEdits))
                }
                steerHold.release()
                try await startupTestEventually(seconds: 15) {
                    publications.revisions.count == 1
                        && !fixture.session.terminalCommitInProgress
                        && !fixture.session.runState.isActive
                }

                XCTAssertEqual(publications.revisions.map(\.terminalState), [.failed], testCase.label)
                let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot, testCase.label)
                XCTAssertEqual(published.statusText, "The first message failed. \(testCase.note)", testCase.label)
                XCTAssertEqual(fixture.errorTexts, ["The first message failed.", testCase.note], testCase.label)
            }
        }

        /// Stop overtakes a steer's send while the steer carries the pending handoff, and a new
        /// message is sent before that send returns. The new message carries the handoff, though
        /// the steer's send returns while the new message waits to be written, and the message
        /// after it doesn't carry the handoff again.
        func testHandoffOfAnOvertakenSteerGoesWithTheNextMessageOnce() async throws {
            let fixture = makeFixture()
            fixture.setPermission(.fullAccess)
            let firstOutcome = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(firstOutcome)
            fixture.session.test_beforeClaudeInitialSendOutcome = { await firstOutcome.wait() }
            let sendHold = try await fixture.sendFirstMessageHoldingLaterSends().sendHold
            try await startupTestEventually { firstOutcome.isWaiting }
            // The steer restarts Claude with the new permission setting. Both resume attempts fail.
            fixture.setPermission(.requireApproval)
            fixture.claude.failingStarts = [.processNotRunning, .initializationFailed("no conversation found")]
            let (steerRow, steerFlush) = try await fixture.submitSteerUntilItsSendHolds("steer", at: sendHold)

            // The first input is registered, but only the steer carries the handoff.
            let handoff = try XCTUnwrap(fixture.session.pendingHandoff.payload)
            XCTAssertTrue(fixture.session.pendingHandoff.isStagedForSend)
            firstOutcome.release()
            try await startupTestEventually { fixture.session.activeRunLiveness?.stage == .running }
            XCTAssertTrue(fixture.session.pendingHandoff.isStagedForSend)
            let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
            fixture.cleanup.join(stop)
            try await startupTestJoin(stop)
            // A new conversation started now still has to leave out the overtaken steer.
            XCTAssertEqual(fixture.session.unsentClaudeSteerItemIDs, [steerRow])

            // The new message waits before its write while the steer's send returns.
            let nextHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(nextHold)
            fixture.claude.sendHold = nextHold
            let sentBefore = fixture.claude.sentMessages.count
            _ = try fixture.submit("next message")
            try await startupTestEventually { nextHold.isWaiting }
            sendHold.release()
            try await startupTestJoin(steerFlush)
            XCTAssertEqual(fixture.session.unsentClaudeSteerItemIDs, [])
            nextHold.release()
            try await startupTestEventually { fixture.claude.sentMessages.count == sentBefore + 1 }
            try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(fixture.session.runID))
            let nextText = try XCTUnwrap(fixture.claude.sentMessages.last)
            XCTAssertTrue(nextText.contains("next message"), nextText)
            XCTAssertTrue(nextText.contains(handoff), nextText)
            let runtime = try fixture.runtime()
            let nextTurn = try XCTUnwrap(fixture.claude.sentTurnIDs.last)
            try await fixture.awaitNextPublication {
                await fixture.answer(nextTurn, with: "next answer", on: runtime)
            }

            _ = try await fixture.sendHostTurn("message after")

            let afterText = try XCTUnwrap(fixture.claude.sentMessages.last)
            XCTAssertTrue(afterText.contains("message after"), afterText)
            XCTAssertFalse(afterText.contains(handoff), afterText)
        }

        /// A run whose MCP route can't be acquired ends as cancelled while a steer sent through
        /// `agent_run` waits for the first message. The result it publishes carries the note.
        func testRunWhoseRouteIsNotAcquiredReportsItsWaitingAgentRunSteer() async throws {
            let fixture = makeFixture(gatedReadinessCalls: [1])
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.activateMCPControl()
            fixture.claude.steeringSupport = .duringReply
            _ = try fixture.submit("first message")
            try await startupTestEventually { fixture.readiness.isWaiting(1) && fixture.session.runState == .running }

            let delivery = try await fixture.viewModel.mcpDispatchInstruction(
                sessionID: fixture.sessionID,
                text: "agent steer",
                allowStartingRun: false
            )
            XCTAssertEqual(delivery, .queuedClaudeInterrupt)
            fixture.readiness.release(1, failingWith: MCPBootstrapReadinessError.readinessHostUnavailable)
            try await startupTestEventually(seconds: 15) {
                publications.revisions.count == 1
                    && !fixture.session.terminalCommitInProgress
                    && !fixture.session.runState.isActive
            }

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.cancelled])
            let published = try XCTUnwrap(publications.revisions.last?.mcpPublicationEnvelope?.snapshot)
            let note = AgentModeRunService.ClaudeUnsentSteerReason.runEnded.agentRunNote
            XCTAssertEqual(published.statusText, "Run cancelled. \(note)")
            XCTAssertFalse(fixture.session.items.contains { $0.kind == .user && $0.text == "agent steer" })
            XCTAssertEqual(fixture.claude.sentMessages.count, 0)
        }

        /// Stop while a steer's text is prepared leaves the pending handoff for the next message,
        /// because the steer that would have carried it wasn't sent.
        func testStopWhileASteerIsPreparedLeavesTheHandoffForTheNextMessage() async throws {
            let fixture = makeFixture()
            fixture.claude.steeringSupport = .duringReply
            _ = try await fixture.sendHostTurn("first message")
            fixture.claude.reportsTurnInFlight = true
            fixture.session.pendingHandoff = .init(payload: "handoff", createdAt: Date(), sourceItemID: nil)
            let preparationHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(preparationHold)
            fixture.viewModel.test_beforeSteeringTextPreparation = { await preparationHold.wait() }
            XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted)
            try await startupTestEventually { preparationHold.isWaiting }
            let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task)

            let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
            fixture.cleanup.join(stop)
            try await startupTestEventually { !fixture.session.runState.isActive }
            preparationHold.release()
            try await startupTestJoin(stop)
            try await startupTestJoin(flush)

            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
            let nextMessage = fixture.viewModel.prependPendingHandoffIfNeeded("next message", session: fixture.session)
            XCTAssertEqual(nextMessage, "handoff\n\nnext message")
        }

        // MARK: - Stop and failures

        /// Stop before a steer is written returns its text once, and the steer isn't sent. This
        /// holds while the steer waits in the queue, after it left the queue, and while its write
        /// waits for the process, on both ways of sending it.
        func testStopWhileASteerIsPreparedRestoresItsTextOnce() async throws {
            enum Hold {
                /// At the steer's first check for a turn in flight.
                case turnInFlight
                /// In the process's send, before the write.
                case write
            }
            let cases: [(label: String, steeringSupport: NativeAgentRuntimeSteeringSupport, hold: Hold)] = [
                ("queued, waiting for the steering support", .undetermined, .turnInFlight),
                ("out of the queue, interrupting the first message", .interruptOnly, .turnInFlight),
                ("written during the reply, waiting for the process", .duringReply, .write),
                ("written after an interrupt, waiting for the process", .interruptOnly, .write)
            ]
            for testCase in cases {
                let fixture = makeFixture()
                let publications = StartupTestPublicationRecorder()
                publications.install(on: fixture.viewModel)
                fixture.claude.steeringSupport = testCase.steeringSupport
                _ = try await fixture.sendHostTurn("first message")
                fixture.claude.reportsTurnInFlight = true
                let hold = StartupTestHeldGate()
                fixture.cleanup.heldGates.append(hold)
                switch testCase.hold {
                case .turnInFlight:
                    fixture.claude.turnInFlightHold = hold
                case .write:
                    fixture.claude.sendHold = hold
                }
                XCTAssertEqual(fixture.viewModel.submitUserTurn(text: "steer", tabID: fixture.tabID), .submitted, testCase.label)
                try await startupTestEventually { hold.isWaiting }
                let flush = try XCTUnwrap(fixture.session.claudeSteeringFlush?.task, testCase.label)

                let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
                fixture.cleanup.join(stop)
                try await startupTestEventually { !fixture.session.runState.isActive }
                hold.release()
                try await startupTestJoin(stop)
                try await startupTestJoin(flush)

                XCTAssertEqual(fixture.draftText, "steer", testCase.label)
                XCTAssertEqual(fixture.claude.sentMessages.count, 1, testCase.label)
                XCTAssertEqual(publications.revisions.map(\.terminalState), [.cancelled], testCase.label)
            }
        }

        /// Stop while a provider turn waits for adoption, before the adoption takes admission,
        /// stops the provider process without starting a run: the previous result stays the last
        /// publication. A follow-up that waited comes back, because nothing would start it.
        func testStopBeforeTheAdoptionTakesAdmissionStopsTheProcessWithoutARun() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            let first = try await fixture.sendHostTurn("first message")
            let publicationHold = try await fixture.answerHoldingPublication(first, with: "first answer", publications: publications)
            _ = try await fixture.startProviderTurn()
            fixture.session.startupTestQueueFollowUp("queued message")

            let stop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
            fixture.cleanup.join(stop)
            try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
            publicationHold.release()
            try await startupTestJoin(stop)

            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
            XCTAssertFalse(fixture.session.runState.isActive)
            XCTAssertNil(fixture.session.activeRunOwnership)
            XCTAssertNil(fixture.session.claudeController)
            XCTAssertEqual(fixture.session.pendingInstructions.count, 0)
            XCTAssertEqual(fixture.draftText, "queued message")
        }

        /// Stop while the adoption holds its startup ticket settles that start as cancelled: one
        /// publication under the start's own attempt, and the provider process stops.
        func testStopWhileTheAdoptionHoldsItsTicketPublishesOneCancelledStart() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.runHostTurn("first message", answer: "first answer")
            let adoptionHold = fixture.holdAdoptionAfterEpochPreparation()
            _ = try await fixture.startProviderTurn()
            try await startupTestEventually { adoptionHold.isWaiting }
            let adoption = try XCTUnwrap(fixture.session.unresolvedStartupTicket)

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
            adoptionHold.release()

            XCTAssertEqual(adoption.phase, .cancelled)
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .cancelled])
            XCTAssertEqual(publications.revisions.last?.ownership, adoption.ownership)
            XCTAssertNil(fixture.session.claudeController)
            try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
            XCTAssertEqual(fixture.claude.sentMessages.count, 1)
        }

        /// A Stop that waits for teardown also waits for a provider process an earlier Stop
        /// withdrew and that is still shutting down, and settles no run of its own.
        func testTeardownStopWaitsForAProcessAnEarlierStopWithdrew() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            let first = try await fixture.sendHostTurn("first message")
            let publicationHold = try await fixture.answerHoldingPublication(first, with: "first answer", publications: publications)
            _ = try await fixture.startProviderTurn()
            let shutdownHold = StartupTestHeldGate()
            fixture.cleanup.heldGates.append(shutdownHold)
            fixture.claude.shutdownHold = shutdownHold
            let firstStop = Task { await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID) }
            fixture.cleanup.join(firstStop)
            try await startupTestEventually { fixture.claude.shutdownsStarted == 1 }
            publicationHold.release()
            try await startupTestJoin(firstStop)

            let secondStop = startupTestRunTracked({
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID, completion: .terminalTeardownCompleted)
            }, in: fixture.cleanup.trackedOperations)
            let returnedDuringShutdown = await startupTestWaitBounded(seconds: 0.3) { secondStop.value }
            XCTAssertFalse(returnedDuringShutdown, "the teardown Stop returned while the withdrawn process was still shutting down")
            shutdownHold.release()
            try await startupTestEventually { secondStop.value }

            XCTAssertEqual(fixture.claude.shutdownObservations.count, 1)
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed])
        }

        /// Stop during a provider turn that waits for approval denies that permission before it
        /// interrupts and stops the process, and the stopped process's later events change nothing.
        func testStopDuringAProviderTurnApprovalDeniesItAndStopsTheProcess() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.runHostTurn("first message", answer: "first answer")
            let runtime = try fixture.runtime()
            await runtime.emit(.providerTurnStarted(turnID: UUID()))
            await runtime.emit(.approvalRequest(startupTestClaudeApprovalRequest(id: "wake-up-permission")))
            try await startupTestEventually { fixture.session.runState == .waitingForApproval }
            XCTAssertEqual(fixture.session.pendingApproval?.requestID, .claudeControl("wake-up-permission"))

            await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID, completion: .terminalTeardownCompleted)

            XCTAssertEqual(fixture.claude.controls, [
                .permissionAnswered(requestID: "wake-up-permission", decision: .cancel),
                .interrupt
            ])
            XCTAssertEqual(fixture.claude.shutdownObservations.count, 1)
            XCTAssertEqual(publications.revisions.map(\.terminalState), [.completed, .cancelled])
            XCTAssertNil(fixture.session.claudeController)
            try await fixture.expectNoChange(after: runtime, emits: Self.content("late output"))
        }

        /// When the process ends while an MCP adoption holds an epoch it prepared, that epoch gets
        /// one failed result carrying the process failure, shown once, and the process stops.
        func testProcessEndDuringAPreparedAdoptionPublishesOneFailureForItsEpoch() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            try await fixture.activateMCPControl()
            try await fixture.runHostTurn("first message", answer: "first answer")
            let adoptionHold = fixture.holdAdoptionAfterEpochPreparation()
            _ = try await fixture.startProviderTurn()
            try await startupTestEventually { adoptionHold.isWaiting }
            XCTAssertNotNil(fixture.session.mcpControlContext?.preparedEpoch)

            try await fixture.runtime().finishEventStream()
            try await startupTestEventually { fixture.coordinator.test_providerRuntimeFailure(for: fixture.session) != nil }
            adoptionHold.release()
            try await startupTestEventually(seconds: 15) {
                publications.revisions.count == 2 && !fixture.session.terminalCommitInProgress
            }

            let failure = try XCTUnwrap(publications.revisions.last)
            XCTAssertEqual(failure.terminalState, .failed)
            XCTAssertEqual(failure.ownership.turnEpoch?.transitionKind, .relatedFollowUp)
            XCTAssertEqual(fixture.errorTexts, [ClaudeAgentModeCoordinator.unexpectedStreamEndMessage])
            XCTAssertNil(fixture.session.claudeController)
        }

        /// Rebinding the tab to another session stops the Claude process of the binding it
        /// replaces, with the provider turn it was adopting, and that process's later events change
        /// nothing.
        func testRebindStopsTheProcessAndTheProviderTurnItWasAdopting() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("first message", answer: "first answer")
            XCTAssertNotNil(fixture.session.activeAgentSessionID)
            let adoptionHold = fixture.holdAdoptionAfterEpochPreparation()
            _ = try await fixture.startProviderTurn()
            try await startupTestEventually { adoptionHold.isWaiting }
            let runtime = try fixture.runtime()

            XCTAssertNotNil(fixture.viewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: fixture.session))
            adoptionHold.release()

            try await startupTestEventually { fixture.claude.shutdownObservations.count == 1 }
            XCTAssertNil(fixture.session.claudeController)
            XCTAssertNil(fixture.session.activeRunOwnership)
            try await fixture.expectNoChange(after: runtime, emits: Self.content("late output"))
        }

        /// A binding transition that ends without replacing the binding keeps the listener. A
        /// provider turn that started during the transition waits it out as provider work, so the
        /// idle gate keeps the process until the turn is routed after the transition, and then it
        /// becomes a run.
        func testProviderTurnDuringATransitionThatKeepsTheBindingBecomesARunAfterIt() async throws {
            let fixture = makeFixture()
            try await fixture.runHostTurn("first message", answer: "first answer")
            let transition = fixture.session.beginPersistentBindingTransition()
            let runtime = try fixture.runtime()
            let wakeUp = UUID()
            await runtime.emit(.providerTurnStarted(turnID: wakeUp))
            await runtime.emit(Self.content("wake-up output"))
            try await startupTestEventually { fixture.coordinator.hasPendingProviderWork(for: fixture.session) }
            let routedDuringTransition = await startupTestWaitBounded(seconds: 0.2) {
                fixture.session.mcpFollowUpRunPending || fixture.session.activeRunOwnership != nil
            }
            XCTAssertFalse(routedDuringTransition, "provider work was routed during the binding transition")

            // No further event arrives, so only the transition's end can release the held turn. The
            // turn counts as provider work until it is routed.
            fixture.session.finishPersistentBindingTransition(generation: transition)
            XCTAssertTrue(fixture.coordinator.hasPendingProviderWork(for: fixture.session))
            try await startupTestEventually { fixture.session.runState == .running }
            try await fixture.awaitNextPublication {
                await runtime.emit(.turnsCompleted(turnIDs: [wakeUp], status: .completed))
            }
            XCTAssertEqual(fixture.assistantTexts, ["first answer", "wake-up output"])
        }

        /// A process failure that waits for the previous run's publication and finds a binding
        /// transition when it ends is reported once the transition ends without replacing the
        /// binding: the session shows it and the process stops.
        func testIdleFailureThatFindsATransitionIsReportedWhenTheTransitionEnds() async throws {
            let fixture = makeFixture()
            let publications = StartupTestPublicationRecorder()
            publications.install(on: fixture.viewModel)
            let first = try await fixture.sendHostTurn("first message")
            let publicationHold = try await fixture.answerHoldingPublication(first, with: "first answer", publications: publications)
            let runtime = try fixture.runtime()
            await runtime.emit(.error("process failed"))
            try await startupTestEventually { fixture.coordinator.test_providerRuntimeFailure(for: fixture.session) != nil }

            let transition = fixture.session.beginPersistentBindingTransition()
            publicationHold.release()
            let reportedDuringTransition = await startupTestWaitBounded(seconds: 0.3) { !fixture.errorTexts.isEmpty }
            XCTAssertFalse(reportedDuringTransition, "the failure was reported during the binding transition")

            fixture.session.finishPersistentBindingTransition(generation: transition)
            try await startupTestEventually { fixture.session.claudeController == nil }
            XCTAssertEqual(fixture.errorTexts, ["process failed"])
        }

        // MARK: - Fixture

        private static func content(_ text: String) -> NativeAgentRuntimeEvent {
            .stream(AIStreamResult(type: "content", text: text))
        }

        /// A Bash call whose result hasn't arrived.
        private static func runningTool(invocationID: UUID) -> NativeAgentRuntimeEvent {
            .stream(AIStreamResult(
                type: "tool_call",
                text: nil,
                toolName: "Bash",
                toolInvocationID: invocationID,
                toolArgsJSON: #"{"command":"sleep 20"}"#
            ))
        }

        /// What the real controller emits for the result Claude Code sends when an interrupt stops a
        /// message before its prompt check. The message's turn is given as `turnID`.
        private static func eventsOfAMessageStoppedBeforeItsPromptCheck(
            turnID: UUID
        ) async throws -> [NativeAgentRuntimeEvent] {
            let controller = ClaudeNativeProcessSessionController(
                runID: UUID(),
                tabID: UUID(),
                windowID: 1,
                workspacePath: nil,
                config: .discovery(commandName: "/usr/bin/false")
            )
            let input = await controller.test_beginTurnTracking()
            _ = await controller.test_acknowledgePositionalInterrupt(sentFor: input)
            let frames: [[String: Any]] = [
                [
                    "type": "system",
                    "subtype": "init",
                    "claude_code_version": "2.1.358",
                    "capabilities": ["msg_lifecycle_v1"]
                ],
                [
                    "type": "result",
                    "subtype": "error_during_execution",
                    "is_error": true,
                    "user_message_uuid": input.uuidString,
                    "user_message_uuids": [input.uuidString],
                    "errors": ["prompt_check: the turn was stopped before its prompt was checked"]
                ]
            ]
            for frame in frames {
                try await controller.test_handleInboundLine(JSONSerialization.data(withJSONObject: frame))
            }
            await controller.shutdown()
            var events: [NativeAgentRuntimeEvent] = []
            var statuses: [NativeAgentRuntimeTurnStatus] = []
            for await event in await controller.events {
                if case let .turnsCompleted(turnIDs, status) = event, turnIDs == [input] {
                    statuses.append(status)
                    events.append(.turnsCompleted(turnIDs: [turnID], status: status))
                } else {
                    events.append(event)
                }
            }
            XCTAssertEqual(statuses, [.failed], "the error result settles the stopped message as failed")
            return events
        }

        /// Waits on the store for a run's result, as `agent_run wait` does in these tests: it passes
        /// over wake-ups that carry no result, and goes on to a related follow-up run. Returns nil
        /// for anything else.
        private static func awaitResult(
            registration: AgentRunSessionStore.Registration,
            epoch: AgentRunTurnEpoch
        ) async -> AgentRunMCPSnapshot? {
            var cursor = AgentRunSessionStore.WaitCursor(registration: registration, epoch: epoch)
            while true {
                switch await AgentRunSessionStore.waitUntilInteresting(cursor: cursor, timeoutSeconds: 15) {
                case let .snapshotReady(snapshot):
                    return snapshot
                case .noteworthySnapshot:
                    continue
                case let .epochAdvanced(next, .relatedFollowUp):
                    cursor = .init(registration: registration, epoch: next)
                default:
                    return nil
                }
            }
        }

        /// A Claude session in a view model whose Claude processes are recording fakes.
        @MainActor
        private final class Fixture: StartupTestSessionFixture {
            let claude: StartupTestClaudeRecorder
            /// The restorations the view model sent the composer, in order. It sends them only while
            /// the tab is on screen.
            private(set) var restorations: [AgentModeViewModel.DraftRestorationEvent] = []
            private var draftRestorations: AnyCancellable?

            init(
                viewModel: AgentModeViewModel,
                session: AgentModeViewModel.TabSession,
                readiness: StartupTestGatedReadiness,
                controller: StartupTestCodexController,
                claude: StartupTestClaudeRecorder
            ) {
                self.claude = claude
                super.init(viewModel: viewModel, session: session, readiness: readiness, controller: controller)
                draftRestorations = viewModel.$draftRestorationEvent
                    .compactMap(\.self)
                    .sink { [weak self] event in
                        MainActor.assumeIsolated { self?.restorations.append(event) }
                    }
            }

            /// The message box text, as the input bar keeps it.
            var draftText: String {
                viewModel.retrieveDraftText(for: tabID)
            }

            /// Types `text` into the message box, as the input bar stores it.
            func type(_ text: String) {
                viewModel.storeEditorDraftText(for: tabID, text)
            }

            /// What a visible message box holding `typed` shows after it receives the restorations
            /// from `restorations[first...]`, or only the last of them. It handles each as the input
            /// bar does.
            func visibleDraftText(typed: String, restorationsFrom first: Int, onlyLast: Bool = false) -> String {
                restorations[first...].suffix(onlyLast ? 1 : .max).reduce(typed) { text, restoration in
                    XCTAssertEqual(restoration.strategy, .replaceAlways, "the input bar merges only for this strategy")
                    return viewModel.mergeDraftForEditor(tabID: restoration.tabID, editorText: text)
                }
            }

            /// The steer's user row is gone and its token estimate with it.
            func expectWithdrawn(_ itemID: UUID, _ label: String, line: UInt = #line) {
                XCTAssertFalse(session.items.contains { $0.id == itemID }, "\(label): its row stayed", line: line)
                XCTAssertFalse(
                    session.pendingNonCodexUserInputTokenQueue.contains { $0.submissionID == itemID },
                    "\(label): its estimate stayed",
                    line: line
                )
            }

            var coordinator: ClaudeAgentModeCoordinator {
                viewModel.claudeCoordinator
            }

            var userRowIDs: [UUID] {
                session.items.filter { $0.kind == .user }.map(\.id)
            }

            var assistantTexts: [String] {
                session.items.filter { $0.kind == .assistant }.map(\.text)
            }

            /// The Claude process the session runs now.
            func runtime() throws -> StartupTestClaudeRuntime {
                try XCTUnwrap(claude.runtimes.last)
            }

            /// Chooses the chat's Claude permission setting.
            func setPermission(_ level: ClaudeAgentToolPreferences.PermissionLevel) {
                session.permissionProfile = .providerOverride(.claude(level))
            }

            func startReplacementWithUnusedPolicy(adopted: Bool) async throws -> (runID: UUID, turnID: UUID) {
                claude.steeringSupport = .duringReply
                setPermission(.fullAccess)
                let runID = try await startReplyRunningATool(duringProviderTurn: adopted)
                claude.processStartsUsePolicies = false
                setPermission(.requireApproval)
                XCTAssertEqual(viewModel.submitUserTurn(text: "steer", tabID: tabID), .submitted)
                try await startupTestEventually { self.claude.sentMessages.count == 2 }
                let unused = await claude.pendingPolicyCount(runID: runID)
                XCTAssertEqual(unused, 1)
                return try (runID, XCTUnwrap(claude.sentTurnIDs.last))
            }

            /// Let the barrier prepare the real teardown at publication, then hold its async work.
            func holdAttemptCleanup() throws -> @MainActor () async throws -> Void {
                let resources = try XCTUnwrap(session.runAttemptTerminalResources)
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                var finished = false
                session.installRunAttemptTerminalResources(ownership: resources.ownership) { state in
                    let teardown = resources.claim(for: resources.ownership, terminalState: state)
                    return {
                        await hold.wait()
                        await teardown?()
                        finished = true
                    }
                }
                return {
                    try await startupTestEventually { hold.isWaiting }
                    hold.release()
                    try await startupTestEventually { finished }
                }
            }

            func checkNextMessageDuringCleanup(_ finishCleanup: @MainActor () async throws -> Void) async throws {
                let turn = try await sendHostTurn("next message", routed: false)
                let runID = try XCTUnwrap(session.runID)
                let waiting = await MCPWindowTestSupport.waitUntil {
                    await MCPRoutingWaiter.debugContinuationCount(runID: runID) == 1
                }
                XCTAssertTrue(waiting)
                func pendingID() async -> UUID? {
                    await ServerNetworkManager.shared.soleUnreservedPendingPolicyID(
                        for: AgentProviderKind.claudeMCPClientID, runID: runID, windowID: viewModel.windowID
                    )
                }
                let before = await pendingID()
                XCTAssertNotNil(before)
                try await finishCleanup()
                let after = await pendingID()
                let waits = await MCPRoutingWaiter.debugContinuationCount(runID: runID)
                XCTAssertEqual(after, before)
                XCTAssertEqual(waits, 1)

                await MCPRoutingWaiter.notifyRouted(runID: runID)
                let process = try runtime()
                try await awaitNextPublication {
                    await self.answer(turn, with: "next answer", on: process)
                }
                XCTAssertEqual(assistantTexts.last, "next answer")
            }

            /// Holds every process's shutdown until the returned gate opens.
            func holdShutdowns() -> StartupTestHeldGate {
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                claude.shutdownHold = hold
                return hold
            }

            /// Starts a reply that has a tool running, to a message or, with `duringProviderTurn`, to
            /// a turn Claude Code starts by itself. Returns the process run ID.
            func startReplyRunningATool(duringProviderTurn: Bool) async throws -> UUID {
                if duringProviderTurn {
                    try await runHostTurn("first message", answer: "first answer")
                    let wakeUp = UUID()
                    try await runtime().emit(.providerTurnStarted(turnID: wakeUp))
                    try await startupTestEventually { self.session.claudeExpectedTurnIDs.contains(wakeUp) }
                } else {
                    _ = try await sendHostTurn("first message")
                }
                let invocationID = UUID()
                try await runtime().emit(ClaudeProviderStartedTurnTests.runningTool(invocationID: invocationID))
                try await startupTestEventually { self.session.items.contains { $0.toolInvocationID == invocationID } }
                claude.reportsTurnInFlight = true
                return try XCTUnwrap(session.runID)
            }

            /// Sends `text` and waits until the process has it and, unless `routed` is false, its run
            /// is routed. Returns the input's turn ID.
            func sendHostTurn(_ text: String, routed: Bool = true) async throws -> UUID {
                let sentBefore = claude.sentMessages.count
                let ticket = try submit(text)
                try await startupTestJoin(ticket.task)
                try await startupTestEventually { self.claude.sentMessages.count == sentBefore + 1 }
                if routed {
                    try await MCPRoutingWaiter.notifyRouted(runID: XCTUnwrap(session.runID))
                }
                return try XCTUnwrap(claude.sentTurnIDs.last)
            }

            /// Sends the first message to a process that takes a steer the way `steeringSupport`
            /// says, then reports a turn in flight and holds every later send before its write.
            /// Returns the first message's turn and the gate holding the sends.
            func sendFirstMessageHoldingLaterSends(
                steeringSupport: NativeAgentRuntimeSteeringSupport = .duringReply
            ) async throws -> (turnID: UUID, sendHold: StartupTestHeldGate) {
                claude.steeringSupport = steeringSupport
                let turnID = try await sendHostTurn("first message")
                claude.reportsTurnInFlight = true
                let sendHold = StartupTestHeldGate()
                cleanup.heldGates.append(sendHold)
                claude.sendHold = sendHold
                return (turnID, sendHold)
            }

            /// Submits `text` as a steer typed in the app and waits until its send holds at
            /// `sendHold`. Returns the steer's row and the flush sending it.
            func submitSteerUntilItsSendHolds(
                _ text: String,
                at sendHold: StartupTestHeldGate,
                file: StaticString = #filePath,
                line: UInt = #line
            ) async throws -> (row: UUID, flush: Task<Void, Never>) {
                XCTAssertEqual(viewModel.submitUserTurn(text: text, tabID: tabID), .submitted, file: file, line: line)
                let row = try XCTUnwrap(userRowIDs.last, file: file, line: line)
                try await startupTestEventually { sendHold.isWaiting }
                let flush = try XCTUnwrap(session.claudeSteeringFlush?.task, file: file, line: line)
                return (row, flush)
            }

            /// Answers `turnID` with `text` as Claude's final reply.
            func answer(_ turnID: UUID, with text: String, on runtime: StartupTestClaudeRuntime) async {
                await runtime.emit(.stream(AIStreamResult(type: "final_content", text: text)))
                await runtime.emit(.turnsCompleted(turnIDs: [turnID], status: .completed))
            }

            /// Sends `text`, answers it with `answer` as Claude's final reply, and waits until its
            /// terminal has published.
            func runHostTurn(_ text: String, answer: String) async throws {
                let turnID = try await sendHostTurn(text)
                let runtime = try runtime()
                try await awaitNextPublication {
                    await self.answer(turnID, with: answer, on: runtime)
                }
            }

            /// Answers `turnID` and holds that answer's publication until the returned gate opens.
            func answerHoldingPublication(
                _ turnID: UUID,
                with text: String,
                publications: StartupTestPublicationRecorder
            ) async throws -> StartupTestHeldGate {
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                publications.hold = hold
                let publishedBefore = publications.revisions.count
                try await answer(turnID, with: text, on: runtime())
                try await startupTestEventually { publications.revisions.count == publishedBefore + 1 && hold.isWaiting }
                return hold
            }

            /// Emits a turn Claude Code starts by itself, then `events`, and waits until the session
            /// counts it as provider work. Returns the turn's ID.
            func startProviderTurn(events: [NativeAgentRuntimeEvent] = []) async throws -> UUID {
                let runtime = try runtime()
                let turnID = UUID()
                await runtime.emit(.providerTurnStarted(turnID: turnID))
                for event in events {
                    await runtime.emit(event)
                }
                try await startupTestEventually { self.coordinator.hasPendingProviderWork(for: self.session) }
                return turnID
            }

            /// Holds every adoption, once it has taken its startup ticket and prepared its epoch,
            /// until the returned gate opens.
            func holdAdoptionAfterEpochPreparation() -> StartupTestHeldGate {
                let hold = StartupTestHeldGate()
                cleanup.heldGates.append(hold)
                viewModel.test_afterClaudeProviderEpochPreparation = { await hold.wait() }
                return hold
            }

            /// Emits `event` on a process the session no longer runs and checks that the transcript
            /// and run state don't change.
            func expectNoChange(
                after runtime: StartupTestClaudeRuntime,
                emits event: NativeAgentRuntimeEvent,
                file: StaticString = #filePath,
                line: UInt = #line
            ) async throws {
                let items = session.items
                let runState = session.runState
                await runtime.emit(event)
                let changed = await startupTestWaitBounded(seconds: 0.3) {
                    self.session.items != items || self.session.runState != runState
                }
                XCTAssertFalse(changed, "a stopped process's event changed the session", file: file, line: line)
            }

            /// Emits a turn Claude Code starts by itself, then `events` and its completion, and
            /// waits until the attempt that adopted it has published.
            func runProviderTurn(events: [NativeAgentRuntimeEvent]) async throws {
                let runtime = try XCTUnwrap(claude.runtimes.last)
                let turnID = UUID()
                try await awaitNextPublication {
                    await runtime.emit(.providerTurnStarted(turnID: turnID))
                    for event in events {
                        await runtime.emit(event)
                    }
                    await runtime.emit(.turnsCompleted(turnIDs: [turnID], status: .completed))
                }
            }

            /// Runs `emit` and waits until the next terminal has published, which must be `state`.
            func awaitNextPublication(
                ending state: AgentSessionRunState = .completed,
                after emit: () async -> Void
            ) async throws {
                let previousCommitID = session.lastTerminalCommitRevision?.commitID
                await emit()
                try await startupTestEventually(seconds: 15) {
                    self.session.lastTerminalCommitRevision?.commitID != previousCommitID
                        && self.session.lastTerminalPublicationResult != nil
                        && !self.session.terminalCommitInProgress
                        && !self.session.runState.isActive
                }
                XCTAssertEqual(session.runState, state, "errors: \(errorTexts)")
            }
        }

        @MainActor
        private final class SavedChat {
            fileprivate(set) var file: URL?
        }

        /// Makes `viewModel` save its chat to a file, as the app does. The result has the file of the
        /// last save.
        private func saveChatToDisk(of viewModel: AgentModeViewModel, workspaceName: String) -> SavedChat {
            var workspace = WorkspaceModel(name: workspaceName, repoPaths: [])
            workspace.customStoragePath = storageRoot
            viewModel.test_setPersistenceWorkspace(workspace)
            let savedChat = SavedChat()
            viewModel.test_setAgentSessionSaver { session, workspace, itemCount in
                let file = try await AgentSessionDataService.shared.saveAgentSession(
                    session,
                    for: workspace,
                    preparation: .alreadyCanonicalTranscript,
                    trustedCanonicalItemCount: itemCount
                )
                await MainActor.run { savedChat.file = file }
                return file
            }
            return savedChat
        }

        private func makeFixture(
            claudeSteeringDeliveryTimeoutSeconds: TimeInterval? = nil,
            gatedReadinessCalls: Set<Int> = []
        ) -> Fixture {
            let readiness = StartupTestGatedReadiness(gatedCalls: gatedReadinessCalls)
            let controller = StartupTestCodexController(gatesStartup: false)
            let claude = StartupTestClaudeRecorder()
            let viewModel = startupTestMakeViewModel(
                storageRoot: storageRoot,
                readiness: readiness,
                controller: controller,
                claude: claude,
                claudeSteeringDeliveryTimeoutSeconds: claudeSteeringDeliveryTimeoutSeconds
            )
            let session = startupTestCodexSession()
            session.selectedAgent = .claudeCode
            let fixture = Fixture(
                viewModel: viewModel,
                session: session,
                readiness: readiness,
                controller: controller,
                claude: claude
            )
            addTeardownBlock { @MainActor in
                await fixture.tearDown()
            }
            return fixture
        }
    }
#endif
