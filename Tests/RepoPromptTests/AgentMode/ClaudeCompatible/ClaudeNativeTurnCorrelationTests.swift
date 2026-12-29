import Foundation
@testable import RepoPromptApp
import XCTest

final class ClaudeNativeTurnCorrelationTests: XCTestCase {
    private typealias CorrelationError = ClaudeNativeTurnCorrelation.CorrelationError

    func testMatchingTurnsOnOnlyForSupportedVersionWithLifecycleCapability() {
        XCTAssertEqual(ClaudeNativeTurnCorrelation().steeringSupport, .undetermined, "Before system/init")
        let cases: [(label: String, payload: [String: Any], enabled: Bool, steering: NativeAgentRuntimeSteeringSupport)] = [
            ("minimum version", initPayload(version: "2.1.292"), true, .interruptOnly),
            ("last version before direct delivery", initPayload(version: "2.1.321"), true, .interruptOnly),
            ("first version with direct delivery", initPayload(version: "2.1.322"), true, .duringReply),
            ("later minor version", initPayload(version: "2.2.0"), true, .duringReply),
            ("earlier patch version", initPayload(version: "2.1.291"), false, .interruptOnly),
            ("earlier major version with a higher patch", initPayload(version: "1.9.999"), false, .interruptOnly),
            ("lifecycle capability missing", initPayload(version: "2.1.358", capabilities: ["interrupt_receipt_v1"]), false, .interruptOnly),
            ("capabilities not a string list", initPayload(version: "2.1.358", capabilities: "msg_lifecycle_v1"), false, .interruptOnly),
            ("two-part version", initPayload(version: "2.1"), false, .interruptOnly),
            ("prerelease suffix", initPayload(version: "2.1.292-beta"), false, .interruptOnly),
            ("signed component", initPayload(version: "+2.1.292"), false, .interruptOnly),
            ("version not a string", initPayload(version: 2.1), false, .interruptOnly),
            ("version missing", initPayload(version: nil), false, .interruptOnly)
        ]
        for testCase in cases {
            var correlation = ClaudeNativeTurnCorrelation()
            correlation.observeInit(testCase.payload)
            XCTAssertEqual(correlation.enabled, testCase.enabled, testCase.label)
            XCTAssertEqual(correlation.steeringSupport, testCase.steering, testCase.label)
        }
    }

    func testResultsSettleExactlyTheHostInputsTheyEchoOnce() throws {
        let first = UUID(), second = UUID(), third = UUID(), foreign = UUID()
        var correlation = ClaudeNativeTurnCorrelation()
        correlation.register(first)
        correlation.observeInit(initPayload())
        correlation.register(second)
        correlation.register(third)

        try correlation.observeActivity(assistant(second))
        XCTAssertEqual(try correlation.resolve(result([second])).inputIDs, [second], "A later input answered first settles alone")
        // Claude Code 2.1.358 names the input that opened the turn in the singular field.
        var grouped = result([third, foreign, first])
        grouped["user_message_uuid"] = third.uuidString
        XCTAssertEqual(
            try correlation.resolve(grouped).inputIDs,
            [third, first],
            "A grouped answer settles its host inputs in its own order, including one sent before matching turned on, and skips a foreign identity"
        )
        XCTAssertFalse(correlation.hasOutstanding)
        XCTAssertEqual(try correlation.resolve(result([third, first])).inputIDs, [], "A duplicate result settles nothing")
    }

    func testMalformedOrContradictoryIdentityFailsWithoutRetiringInputs() throws {
        let running = UUID(), queued = UUID()
        var correlation = matchingCorrelation()
        correlation.register(running)
        correlation.register(queued)
        try correlation.observeActivity(assistant(running))

        let cases: [(label: String, payload: [String: Any], error: CorrelationError)] = [
            ("malformed UUID after a valid one", ["type": "result", "user_message_uuids": [queued.uuidString, "not-a-uuid"]], .invalidInputIdentity),
            ("plural not a string list", ["type": "result", "user_message_uuids": queued.uuidString], .invalidInputIdentity),
            (
                "65 entries, counted before duplicates are removed",
                ["type": "result", "user_message_uuids": Array(repeating: queued.uuidString, count: 65)],
                .invalidInputIdentity
            ),
            (
                "singular names an input outside a plural group that answers the execution",
                ["type": "result", "user_message_uuids": [running.uuidString], "user_message_uuid": queued.uuidString],
                .invalidInputIdentity
            ),
            ("singular with an empty plural", ["type": "result", "user_message_uuids": [String](), "user_message_uuid": queued.uuidString], .invalidInputIdentity),
            ("answer omits the running execution's input", result([queued]), .missingAnswerIdentity),
            ("unstamped answer to a host execution", result(), .missingAnswerIdentity)
        ]
        for testCase in cases {
            XCTAssertThrowsError(try correlation.resolve(testCase.payload), testCase.label) { error in
                XCTAssertEqual(error as? CorrelationError, testCase.error, testCase.label)
            }
        }

        let sixtyFourEntries = [running.uuidString] + Array(repeating: queued.uuidString, count: 63)
        let answer: [String: Any] = ["type": "result", "user_message_uuids": sixtyFourEntries, "user_message_uuid": queued.uuidString]
        XCTAssertEqual(try correlation.resolve(answer).inputIDs, [running, queued], "Rejected results retired no input, and 64 entries are within the cap")
    }

    func testErrorResultBeforeExecutionEvidenceFailsUnlessInterruptIsPending() throws {
        let input = UUID()
        var errorResult = result()
        errorResult["subtype"] = "error_during_execution"
        errorResult["is_error"] = true

        var withoutInterrupt = matchingCorrelation()
        withoutInterrupt.register(input)
        XCTAssertThrowsError(try withoutInterrupt.resolve(errorResult)) { error in
            XCTAssertEqual(error as? CorrelationError, .missingAnswerIdentity)
        }

        var withInterrupt = matchingCorrelation()
        withInterrupt.register(input)
        _ = withInterrupt.beginInterrupt()
        XCTAssertEqual(try withInterrupt.resolve(errorResult).inputIDs, [], "The aborted turn's error answers no queued input")
        XCTAssertEqual(try withInterrupt.resolve(result([input])).inputIDs, [input])
    }

    func testInterruptCannotCancelALaterInput() throws {
        enum Ordering: CaseIterable {
            case resultBeforeAcknowledgement
            case acknowledgementBeforeExecutionEvidence
            case timeoutBeforeExecutionEvidence
        }
        for ordering in Ordering.allCases {
            let later = UUID()
            var correlation = matchingCorrelation()
            switch ordering {
            case .resultBeforeAcknowledgement:
                let running = UUID()
                correlation.register(running)
                try correlation.observeActivity(assistant(running))
                let token = correlation.beginInterrupt()
                correlation.register(later)
                XCTAssertTrue(try correlation.resolve(result([running])).interrupted, "The interrupt applies to the execution running when it was requested")
                XCTAssertFalse(correlation.isInterruptPending(token))
                correlation.acknowledgeInterrupt(token)
            case .acknowledgementBeforeExecutionEvidence:
                correlation.register(later)
                let token = correlation.beginInterrupt()
                correlation.acknowledgeInterrupt(token)
            case .timeoutBeforeExecutionEvidence:
                correlation.register(later)
                let token = correlation.beginInterrupt()
                correlation.abandonInterrupt(token)
            }
            try correlation.observeActivity(assistant(later))
            let resolution = try correlation.resolve(result([later]))
            XCTAssertEqual(resolution.inputIDs, [later], "\(ordering)")
            XCTAssertFalse(resolution.interrupted, "\(ordering)")
        }
    }

    func testProviderExecutionOwnsItsOutputAndIsNamedByItsResult() throws {
        let queued = UUID(), foreign = UUID()
        let cases: [(label: String, activity: [String: Any], answer: [String: Any])] = [
            ("unstamped activity", assistant(), result()),
            ("activity stamped only with a foreign identity", assistant(foreign), result([foreign]))
        ]
        for testCase in cases {
            var correlation = matchingCorrelation()
            correlation.register(queued)
            XCTAssertEqual(try correlation.observeActivity(testCase.activity), .provider, testCase.label)
            let providerTurnID = try XCTUnwrap(correlation.providerTurnID, testCase.label)
            var retired = correlation
            XCTAssertEqual(retired.drain(), [queued, providerTurnID], "Retiring the transport also fails the provider turn: \(testCase.label)")

            let resolution = try correlation.resolve(testCase.answer)
            XCTAssertEqual(resolution.inputIDs, [], testCase.label)
            XCTAssertEqual(resolution.providerTurnID, providerTurnID, testCase.label)
            XCTAssertNil(correlation.providerTurnID, testCase.label)
            XCTAssertEqual(try correlation.resolve(result([queued])).inputIDs, [queued], testCase.label)
        }

        var hostExecution = matchingCorrelation()
        hostExecution.register(queued)
        XCTAssertEqual(try hostExecution.observeActivity(assistant(queued)), .host)
        XCTAssertNil(hostExecution.providerTurnID, "Activity for a known host input isn't provider work")
    }

    func testProviderExecutionThatPicksUpHostInputHandsItTheOutputAndSettlesBoth() throws {
        let host = UUID()
        var correlation = matchingCorrelation()
        correlation.register(host)
        XCTAssertEqual(try correlation.observeActivity(assistant()), .provider)
        let providerTurnID = try XCTUnwrap(correlation.providerTurnID)

        XCTAssertEqual(try correlation.observeActivity(assistant(host)), .host, "Claude Code picked the host input up into its own turn")
        XCTAssertEqual(correlation.providerTurnID, providerTurnID, "Picking up input doesn't start another turn")
        XCTAssertNil(try correlation.observeActivity(assistant(UUID())), "A foreign message in that turn belongs to no run")

        let resolution = try correlation.resolve(result([host]))
        XCTAssertEqual(resolution.inputIDs, [host])
        XCTAssertEqual(resolution.providerTurnID, providerTurnID, "One result settles the host input and the provider turn together")
    }

    // MARK: - Controller ingress

    func testProviderStartedTurnIsInFlightUntilItsCompletion() async throws {
        let controller = makeController()
        try await feed(initPayload(), to: controller)
        try await feed(sessionState("running"), to: controller)
        try await feed(assistant(text: "The background task finished; reading its output."), to: controller)
        let probeDuringTurn = await controller.idleProbe()
        let sendSeesTurn = await controller.hasTurnInFlight
        XCTAssertTrue(probeDuringTurn.turnInFlight, "The idle gate must not retire the process during the turn")
        XCTAssertTrue(sendSeesTurn, "A send during the turn must treat it as running")

        try await feed(result(text: "Done."), to: controller)
        let probeAwaitingIdle = await controller.idleProbe()
        let sendSeesDeferredCompletion = await controller.hasTurnInFlight
        XCTAssertTrue(probeAwaitingIdle.turnInFlight, "The turn stays busy until Claude Code reports idle")
        XCTAssertTrue(sendSeesDeferredCompletion)

        try await feed(sessionState("idle"), to: controller)
        let probeAfterTurn = await controller.idleProbe()
        let sendAfterTurn = await controller.hasTurnInFlight
        XCTAssertFalse(probeAfterTurn.turnInFlight)
        XCTAssertFalse(sendAfterTurn)

        let events = await eventsAfterShutdown(of: controller)
        let started = providerTurnStarts(in: events)
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(
            settlements(in: events),
            started.map { Settlement(turnIDs: [$0], status: .completed) },
            "The completion names the turn its start announced"
        )
    }

    func testProviderTurnIsAnnouncedBeforeItsOutputOrApprovalRequest() async throws {
        let cases: [(label: String, firstEvidence: [String: Any])] = [
            ("output first", assistant(text: "wake-up output")),
            ("approval request first", approvalRequest())
        ]
        for testCase in cases {
            let controller = makeController()
            try await feed(initPayload(), to: controller)
            try await feed(testCase.firstEvidence, to: controller)
            try await feed(assistant(text: "more wake-up output"), to: controller)
            try await feed(result(text: "wake-up answer"), to: controller)

            let events = await eventsAfterShutdown(of: controller)
            let started = providerTurnStarts(in: events)
            XCTAssertEqual(started.count, 1, testCase.label)
            let startIndex = try XCTUnwrap(events.firstIndex { event in
                if case .providerTurnStarted = event {
                    return true
                }
                return false
            }, testCase.label)
            let firstTurnEventIndex = try XCTUnwrap(events.firstIndex { event in
                switch event {
                case .approvalRequest: true
                case let .stream(result): result.text?.contains("wake-up") == true
                default: false
                }
            }, testCase.label)
            XCTAssertLessThan(startIndex, firstTurnEventIndex, testCase.label)
            let text = streamText(in: events)
            XCTAssertTrue(text.contains("more wake-up output"), testCase.label)
            XCTAssertTrue(text.contains("wake-up answer"), testCase.label)
            XCTAssertEqual(settlements(in: events), started.map { Settlement(turnIDs: [$0], status: .completed) }, testCase.label)
        }
    }

    func testFramesWithoutMainThreadActivityStartNoProviderTurn() async throws {
        let controller = makeController()
        try await feed(initPayload(), to: controller)
        // The frames Claude Code 2.1.319 sent around a background command's end, before its wake-up
        // turn, plus subagent and orphan tool output and results no execution preceded.
        var subagentMessage = assistant(text: "subagent text")
        subagentMessage["parent_tool_use_id"] = "toolu_agent"
        let frames: [[String: Any]] = [
            ["type": "system", "subtype": "task_started", "task_id": "task-1", "task_type": "local_bash", "tool_use_id": "toolu_bg", "description": "Sleep 60 seconds"],
            ["type": "system", "subtype": "task_updated", "task_id": "task-1", "patch": ["status": "completed"]],
            ["type": "system", "subtype": "task_notification", "task_id": "task-1", "tool_use_id": "toolu_bg", "status": "completed", "summary": "Background command completed (exit code 0)"],
            ["type": "system", "subtype": "background_tasks_changed", "tasks": [[String: Any]]()],
            initPayload(),
            ["type": "system", "subtype": "thinking_tokens", "estimated_tokens": 50, "estimated_tokens_delta": 50],
            ["type": "system", "subtype": "notification", "key": "stop-hook-error", "text": "Stop hook error occurred"],
            subagentMessage,
            ["type": "stream_event", "parentToolUseId": "toolu_agent", "event": ["type": "message_start"]],
            ["type": "command_lifecycle", "parent_tool_use_id": "toolu_agent", "state": "started", "command_uuid": UUID().uuidString],
            ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_orphan", "content": "orphan output"]]]],
            result(text: "result with no execution"),
            result([UUID()], text: "foreign result with no execution")
        ]
        for frame in frames {
            try await feed(frame, to: controller)
        }
        let probeAfterFrames = await controller.idleProbe()
        let sendSeesTurn = await controller.hasTurnInFlight
        XCTAssertFalse(probeAfterFrames.turnInFlight)
        XCTAssertFalse(sendSeesTurn)

        // The wake-up turn's first main-thread frame does start it.
        try await feed(assistant(text: "The background command finished."), to: controller)
        let events = await eventsAfterShutdown(of: controller)
        XCTAssertEqual(providerTurnStarts(in: events).count, 1)
        XCTAssertEqual(settlements(in: events), [], "Results no execution preceded settle nothing")
    }

    func testUnsolicitedTurnCannotSettleOrSpeakForQueuedHostInput() async throws {
        let controller = makeController()
        let windows = ["claude-haiku-4-5": 200_000, "claude-opus-4-5[1m]": 1_000_000]
        try await feed(initPayload(), to: controller)
        try await feed(assistant(text: "provider wake-up text", model: "claude-haiku-4-5"), to: controller)
        let host = await controller.test_beginTurnTracking()
        try await feed(approvalRequest(), to: controller)
        await controller.test_handleInboundLine(Data("provider plaintext recovered while the queued input waited for service".utf8))
        try await feed(result(text: "provider wake-up answer", windows: windows), to: controller)
        let hostStillPending = await controller.hasTurnInFlight
        XCTAssertTrue(hostStillPending, "The wake-up turn's result must not settle the queued input")

        for parentKey in ["parent_tool_use_id", "parentToolUseId"] {
            var subagent = assistant(host, text: "subagent text stamped with the host input")
            subagent[parentKey] = "toolu_parent"
            try await feed(subagent, to: controller)
        }
        // Had a subagent frame claimed the main thread for the host input, this text would belong
        // to the host input instead of starting a second provider turn.
        try await feed(assistant(text: "provider main-thread text after subagent frames"), to: controller)
        try await feed(assistant(host, text: "owned text", model: "claude-opus-4-5"), to: controller)
        try await feed(assistant(UUID(), text: "unowned text from a foreign input", model: "claude-haiku-4-5"), to: controller)
        try await feed([
            "type": "stream_event",
            "user_message_uuid": UUID().uuidString,
            "event": ["type": "message_start", "message": ["model": "claude-haiku-4-5"]]
        ], to: controller)
        try await feed(result([host], text: "owned final", windows: windows), to: controller)
        try await feed(result([host], text: "unowned duplicate answer"), to: controller)

        let events = await eventsAfterShutdown(of: controller)
        // The unstamped text after the subagent frames starts a second provider turn, which then
        // picks up the host input, so one result settles both.
        let started = providerTurnStarts(in: events)
        XCTAssertEqual(started.count, 2)
        XCTAssertEqual(settlements(in: events), [
            Settlement(turnIDs: Array(started.prefix(1)), status: .completed),
            Settlement(turnIDs: [host] + started.dropFirst(), status: .completed)
        ])
        let text = streamText(in: events)
        XCTAssertFalse(text.contains("unowned"), text)
        XCTAssertFalse(text.contains("subagent text"), text)
        XCTAssertTrue(text.contains("provider wake-up text"), text)
        XCTAssertTrue(text.contains("provider plaintext recovered"), text)
        XCTAssertTrue(text.contains("provider wake-up answer"), text)
        XCTAssertTrue(text.contains("provider main-thread text after subagent frames"), text)
        XCTAssertTrue(text.contains("owned text"), text)
        XCTAssertTrue(text.contains("owned final"), text)
        XCTAssertTrue(events.contains { event in
            if case .approvalRequest = event {
                return true
            }
            return false
        }, "Ownership filtering withholds output, not approvals")
        let reportedWindows = events.compactMap { event -> Int? in
            guard case let .stream(result) = event else { return nil }
            return result.modelContextWindow
        }
        XCTAssertEqual(reportedWindows, [200_000, 1_000_000], "Each result reports the window of the model its own turn named")
    }

    func testPositionalCompletionEmitsOneTurnCompletedAtTheLifecycleBoundary() async throws {
        for observesLifecycle in [false, true] {
            let label = observesLifecycle ? "deferred until idle" : "immediate without lifecycle events"
            let controller = makeController()
            try await feed(initPayload(version: "2.1.291", capabilities: [String]()), to: controller)
            let input = await controller.test_beginTurnTracking()
            if observesLifecycle {
                try await feed(sessionState("running"), to: controller)
            }

            try await feed(result(), to: controller)
            let pendingAfterResult = await controller.hasTurnInFlight
            XCTAssertEqual(pendingAfterResult, observesLifecycle, label)
            if observesLifecycle {
                try await feed(sessionState("idle"), to: controller)
            }
            let pendingAfterBoundary = await controller.hasTurnInFlight
            XCTAssertFalse(pendingAfterBoundary, label)

            // Shutdown flushes deferred completions, so inspect delivery before shutdown.
            let stream = await controller.events
            await controller.resetEventsStreamForNewRun()
            var positional: [Settlement] = []
            for await event in stream {
                switch event {
                case let .turnCompleted(turnID, status):
                    positional.append(Settlement(turnIDs: [turnID], status: status))
                case .turnsCompleted:
                    XCTFail("Positional settlement must not emit a keyed completion: \(label)")
                default:
                    break
                }
            }
            XCTAssertEqual(positional, [Settlement(turnIDs: [input], status: .completed)], label)
            await controller.shutdown()
        }
    }

    func testDeferredCompletionKeepsTheInputItsResultAnswered() async throws {
        let controller = makeController()
        try await feed(initPayload(), to: controller)
        try await feed(sessionState("running"), to: controller)
        let first = await controller.test_beginTurnTracking()
        // Claude Code runs a wake-up turn before it serves the queued input.
        try await feed(assistant(text: "wake-up turn"), to: controller)
        try await feed(result(text: "wake-up answer"), to: controller)
        try await feed(sessionState("idle"), to: controller)
        try await feed(assistant(first), to: controller)
        try await feed(result([first]), to: controller)
        let second = await controller.test_beginTurnTracking()
        try await feed(sessionState("idle"), to: controller)
        let secondStillPending = await controller.hasTurnInFlight
        XCTAssertTrue(secondStillPending, "An input sent after the first answer must wait for its own")

        // Finish the stream without shutdown, which would flush deferred completions itself.
        let stream = await controller.events
        await controller.resetEventsStreamForNewRun()
        var events: [ClaudeNativeProcessSessionController.Event] = []
        for await event in stream {
            events.append(event)
        }
        let wakeUp = providerTurnStarts(in: events)
        XCTAssertEqual(wakeUp.count, 1)
        XCTAssertEqual(
            settlements(in: events),
            [Settlement(turnIDs: wakeUp, status: .completed), Settlement(turnIDs: [first], status: .completed)],
            "Each idle frame settles one earlier result's targets, never the second input"
        )
        let timeline = events.compactMap { event -> String? in
            switch event {
            case let .stream(result) where result.type == "final_content": "answer: \(result.text ?? "")"
            case let .stream(result) where result.type == "message_stop": "stop"
            case let .stream(result) where result.type == "session_state_changed": "state: \(result.text ?? "")"
            case .answerEnded: "answer ended"
            default: nil
            }
        }
        XCTAssertEqual(
            timeline,
            [
                "state: running",
                "answer: wake-up answer", "stop", "answer ended", "state: idle",
                "answer: answer", "stop", "answer ended", "state: idle"
            ],
            "An answer's end follows all its output, before idle releases its completion"
        )
        await controller.shutdown()
    }

    func testHookBlockRetiresOnlyTheInputNoResultWillName() async throws {
        // Frame orders recorded from Claude Code 2.1.358. A notice right after `started X` and
        // `completed X` blocked X alone, when X is a steer sent during the reply. Any other notice
        // is followed by a result that names every blocked input, or the result's missing name is
        // reported as a correlation failure.
        enum Sequence: CaseIterable {
            case blockedMidTurn
            case earlierOfTwoBlockedMidTurn
            case laterOfTwoBlockedMidTurn
            case twoMergedInTheirOwnTurn
            case blockedDuringProviderTurn
            case standardInputMidTurn
            case frameBeforeTheNotice
            case damagedLineBeforeTheNotice
        }
        let notice = "UserPromptSubmit operation blocked by hook: not now"
        let correlationFailure = "Claude input correlation failed; the process must be restarted."
        for sequence in Sequence.allCases {
            let label = "\(sequence)"
            let controller = makeController()
            try await feed(initPayload(version: "2.1.358"), to: controller)
            var expected: [Settlement]
            var expectedErrorRows = [notice]
            var expectedProcessFailures: [String] = []
            switch sequence {
            case .blockedMidTurn:
                let first = await controller.test_beginTurnTracking()
                try await feed(assistant(first, text: "calling a tool"), to: controller)
                let steer = await controller.test_beginTurnTracking(delivery: .duringReply)
                for frame in [
                    lifecycle("started", steer), lifecycle("completed", steer), hookBlockNotice(notice),
                    assistant(first, text: "the tool finished"), result([first])
                ] {
                    try await feed(frame, to: controller)
                }
                expected = [Settlement(turnIDs: [steer], status: .failed), Settlement(turnIDs: [first], status: .completed)]
            case .standardInputMidTurn, .frameBeforeTheNotice, .damagedLineBeforeTheNotice:
                // The notice retires nothing: the input wasn't sent during the reply, or something
                // came between its `completed` frame and the notice. That can be another frame, or
                // unreadable text in one damaged line that holds all three frames. The result doesn't
                // name the input its execution took in, which fails the process as before.
                let first = await controller.test_beginTurnTracking()
                try await feed(assistant(first, text: "calling a tool"), to: controller)
                let steer = await controller.test_beginTurnTracking(
                    delivery: sequence == .standardInputMidTurn ? .standard : .duringReply
                )
                let between: [[String: Any]] = sequence == .frameBeforeTheNotice ? [["type": "keep_alive"]] : []
                if sequence == .damagedLineBeforeTheNotice {
                    var line = try JSONSerialization.data(withJSONObject: lifecycle("started", steer))
                    try line.append(JSONSerialization.data(withJSONObject: lifecycle("completed", steer)))
                    line.append(Data("lost frame".utf8))
                    try line.append(JSONSerialization.data(withJSONObject: hookBlockNotice(notice)))
                    await controller.test_handleInboundLine(line)
                } else {
                    for frame in [lifecycle("started", steer), lifecycle("completed", steer)] + between + [hookBlockNotice(notice)] {
                        try await feed(frame, to: controller)
                    }
                }
                for frame in [assistant(first, text: "the tool finished"), result([first])] {
                    try await feed(frame, to: controller)
                }
                expected = [Settlement(turnIDs: [first], status: .failed), Settlement(turnIDs: [steer], status: .failed)]
                expectedErrorRows = []
                expectedProcessFailures = [correlationFailure]
            case .earlierOfTwoBlockedMidTurn, .laterOfTwoBlockedMidTurn:
                // Both recorded orders take the blocked steer in first, whichever was sent first.
                let first = await controller.test_beginTurnTracking()
                try await feed(assistant(first, text: "calling a tool"), to: controller)
                let earlier = await controller.test_beginTurnTracking(delivery: .duringReply)
                let later = await controller.test_beginTurnTracking(delivery: .duringReply)
                let (blocked, accepted) = sequence == .earlierOfTwoBlockedMidTurn ? (earlier, later) : (later, earlier)
                for frame in [
                    lifecycle("started", blocked), lifecycle("completed", blocked), hookBlockNotice(notice),
                    lifecycle("started", accepted), lifecycle("completed", accepted),
                    assistant(first, text: "the tool finished"), result([first, accepted])
                ] {
                    try await feed(frame, to: controller)
                }
                expected = [
                    Settlement(turnIDs: [blocked], status: .failed),
                    Settlement(turnIDs: [first, accepted], status: .completed)
                ]
            case .twoMergedInTheirOwnTurn:
                let blocked = await controller.test_beginTurnTracking(delivery: .duringReply)
                let accepted = await controller.test_beginTurnTracking(delivery: .duringReply)
                for frame in [
                    lifecycle("started", blocked), lifecycle("started", accepted), initPayload(version: "2.1.358"),
                    hookBlockNotice(notice), result([blocked, accepted], text: notice)
                ] {
                    try await feed(frame, to: controller)
                }
                expected = [Settlement(turnIDs: [blocked, accepted], status: .completed)]
                expectedErrorRows = []
            case .blockedDuringProviderTurn:
                try await feed(assistant(text: "wake-up turn calling a tool"), to: controller)
                let steer = await controller.test_beginTurnTracking(delivery: .duringReply)
                for frame in [
                    lifecycle("started", steer), lifecycle("completed", steer), hookBlockNotice(notice),
                    assistant(text: "the wake-up turn goes on"), result(text: "wake-up answer")
                ] {
                    try await feed(frame, to: controller)
                }
                expected = [Settlement(turnIDs: [steer], status: .failed)]
            }
            let waitsForMore = await controller.hasTurnInFlight
            XCTAssertFalse(waitsForMore, "No input is left waiting for a result: \(label)")
            let events = await eventsAfterShutdown(of: controller)
            if sequence == .blockedDuringProviderTurn {
                expected.append(Settlement(turnIDs: providerTurnStarts(in: events), status: .completed))
                XCTAssertTrue(streamText(in: events).contains("the wake-up turn goes on"), "The provider turn keeps its output")
            }
            XCTAssertEqual(settlements(in: events), expected, label)
            XCTAssertEqual(errorRows(in: events), expectedErrorRows, label)
            let processFailures = events.compactMap { event -> String? in
                guard case let .error(message) = event else { return nil }
                return message
            }
            XCTAssertEqual(processFailures, expectedProcessFailures, label)
        }
    }

    func testSendFromACancelledTaskIsRefusedBeforeTheWrite() async {
        let controller = makeController()
        let send = Task { () -> Error? in
            while !Task.isCancelled {
                await Task.yield()
            }
            do {
                _ = try await controller.sendUserMessage("message", delivery: .standard)
                return nil
            } catch {
                return error
            }
        }
        send.cancel()
        let error = await send.value
        guard case .cancelledBeforeWrite = error as? ClaudeNativeProcessSessionController.ControllerError else {
            return XCTFail("Expected a refusal before the write, got \(String(describing: error))")
        }
    }

    /// Covers the check that `interruptTurn` makes when its acknowledgement arrives, not the request.
    func testPositionalInterruptCancelsOnlyTheInputItWasSentFor() async throws {
        // Without the lifecycle, results settle by position. The interrupt is sent for the oldest
        // outstanding input, whose result can arrive before or after the acknowledgement. The steer
        // is written after the acknowledgement.
        for resultFirst in [true, false] {
            let label = resultFirst ? "result before the acknowledgement" : "acknowledgement before the result"
            let controller = makeController()
            try await feed(initPayload(version: "2.1.291", capabilities: [String]()), to: controller)
            let first = await controller.test_beginTurnTracking()
            let target = await controller.test_positionalInterruptTarget()
            XCTAssertEqual(target, first, label)
            if resultFirst {
                try await feed(result(), to: controller)
            }
            let marksNextResult = await controller.test_acknowledgePositionalInterrupt(sentFor: target)
            XCTAssertEqual(marksNextResult, !resultFirst, label)
            if !resultFirst {
                try await feed(result(), to: controller)
            }
            let steer = await controller.test_beginTurnTracking()
            try await feed(result(text: "steer answer"), to: controller)

            let events = await eventsAfterShutdown(of: controller)
            XCTAssertEqual(settlements(in: events), [
                Settlement(turnIDs: [first], status: resultFirst ? .completed : .cancelled),
                Settlement(turnIDs: [steer], status: .completed)
            ], label)
        }
    }

    func testStdoutEOFReportsAnsweredOutcomeOnceAndFailsOnlyUnansweredInputs() async throws {
        let controller = makeController()
        try await feed(initPayload(), to: controller)
        try await feed(sessionState("running"), to: controller)
        let unanswered = await controller.test_beginTurnTracking()
        let answered = await controller.test_beginTurnTracking()
        try await feed(assistant(answered), to: controller)
        try await feed(result([answered]), to: controller)

        await controller.test_handleStdoutEOF()
        var events: [ClaudeNativeProcessSessionController.Event] = []
        for await event in await controller.events {
            events.append(event)
        }
        XCTAssertEqual(settlements(in: events), [
            Settlement(turnIDs: [answered], status: .completed),
            Settlement(turnIDs: [unanswered], status: .failed)
        ])
    }

    func testCorrelationFailureIsReportedWhenStdoutClosesRightAfterIt() async throws {
        let controller = makeController()
        try await feed(initPayload(), to: controller)
        let input = await controller.test_beginTurnTracking()
        try await feed(assistant(input), to: controller)
        var malformed = result([input])
        malformed["user_message_uuid"] = "not-a-uuid"
        // The CLI's last line has no newline, so it's handled while stdout closes.
        try await controller.test_handleStdoutChunk(JSONSerialization.data(withJSONObject: malformed))
        await controller.test_handleStdoutEOF()

        var events: [ClaudeNativeProcessSessionController.Event] = []
        for await event in await controller.events {
            events.append(event)
        }
        let errors = events.compactMap { event -> String? in
            guard case let .error(message) = event else { return nil }
            return message
        }
        XCTAssertEqual(errors, ["Claude input correlation failed; the process must be restarted."])
        XCTAssertEqual(settlements(in: events), [Settlement(turnIDs: [input], status: .failed)])
    }

    #if DEBUG
        @MainActor
        func testAResultWithANewIDCompletesTheCallWithoutAnID() async {
            let firstID = UUID(), secondID = UUID()
            let first = AgentChatItem.toolCall(name: "Bash", argsJSON: #"{"command":"echo first"}"#)
            let second = AgentChatItem.toolCall(name: "Bash", invocationID: secondID, argsJSON: #"{"command":"echo second"}"#)

            let rows = await applyBashResults([(firstID, "first"), (secondID, "second")], to: [first, second])

            XCTAssertEqual(rows.map(\.id), [first.id, second.id])
            XCTAssertEqual(rows.map(\.toolInvocationID), [firstID, secondID])
            XCTAssertEqual(rows.map(\.toolResultJSON), ["first", "second"])
        }

        @MainActor
        func testAResultWithANewIDLeavesAnIdentifiedCallPending() async {
            let callID = UUID(), resultID = UUID()
            let call = AgentChatItem.toolCall(name: "Bash", invocationID: callID, argsJSON: #"{"command":"echo pending"}"#)

            let rows = await applyBashResults([(resultID, "partial"), (resultID, "complete")], to: [call])

            XCTAssertEqual(rows.map(\.kind), [.toolCall, .toolResult])
            XCTAssertEqual(rows.map(\.toolInvocationID), [callID, resultID])
            XCTAssertEqual(rows.map(\.toolResultJSON), [nil, "complete"])
        }

        @MainActor
        func testOnlyAKnownIDCanMatchAcrossClaudeOutputSegments() async {
            let id = UUID()
            let call = AgentChatItem.toolCall(name: "Bash", invocationID: id, argsJSON: #"{"command":"echo running"}"#)
            let pending = AgentChatItem.toolCall(name: "Bash", argsJSON: nil)

            let rows = await applyBashResults([(id, "running"), (UUID(), "new")], to: [call, pending], startNewOutputSegment: true)

            XCTAssertEqual(rows.first?.id, call.id)
            XCTAssertEqual(rows.map(\.kind), [.toolResult, .toolCall, .toolResult])
            XCTAssertEqual(rows.map(\.toolResultJSON), ["running", nil, "new"])
        }

        @MainActor
        func testAResultCannotCompleteACallFromAnEarlierTurn() async {
            let oldID = UUID()
            let calls: [AgentChatItem] = [
                .toolCall(name: "Bash", invocationID: oldID, argsJSON: nil),
                .toolCall(name: "Bash", argsJSON: nil),
                .user("Next turn")
            ]

            let rows = await applyBashResults([(UUID(), "new"), (oldID, "late")], to: calls)

            XCTAssertEqual(rows.map(\.kind), [.toolCall, .toolCall, .user, .toolResult, .toolResult])
            XCTAssertEqual(rows.map(\.toolResultJSON), [nil, nil, nil, "new", "late"])
        }

        @MainActor
        func testAResultWithoutAnIDTakesTheLastPendingCallByNameInTheActiveTurn() async {
            let id = UUID()
            let calls: [AgentChatItem] = [
                .toolCall(name: "Bash", argsJSON: nil),
                .user("Next turn"),
                .toolCall(name: "Bash", argsJSON: nil),
                .toolCall(name: "Bash", invocationID: id, argsJSON: nil),
                .toolCall(name: "Read", argsJSON: nil)
            ]

            let rows = await applyBashResults([(nil, "second"), (nil, "first"), (nil, "unmatched")], to: calls)

            XCTAssertEqual(rows.map(\.toolResultJSON), [nil, nil, "first", "second", nil, "unmatched"])
            XCTAssertEqual(rows.map(\.toolInvocationID), [nil, nil, nil, id, nil, nil])
        }

        @MainActor
        private func applyBashResults(
            _ results: [(UUID?, String)],
            to items: [AgentChatItem],
            startNewOutputSegment: Bool = false
        ) async -> [AgentChatItem] {
            let viewModel = AgentModeViewModel(
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Unexpected Codex launch") }
            )
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            let runID = UUID()
            session.installRunID(runID)
            let attempt = session.beginRunAttempt(source: "tool-results")
            session.claudeProviderOutputBoundary = (attempt.attemptID, session.nextSequenceIndex)
            for item in items {
                session.appendItem(item)
            }
            if startNewOutputSegment {
                session.claudeProviderOutputBoundary = (attempt.attemptID, session.nextSequenceIndex)
            }

            for (id, output) in results {
                let result = AIStreamResult(type: "tool_result", text: nil, toolName: "Bash", toolInvocationID: id, toolResultJSON: output)
                await viewModel.test_handleStreamResult(result, session: session, runID: runID, runAttemptID: attempt.attemptID)
            }
            return session.items
        }
    #endif

    // MARK: - Runner settlement

    @MainActor
    func testCompletionRetiresEveryAnsweredInputBeforeDecidingTheRunEnds() throws {
        typealias Runner = ClaudeIntegratedAgentModeRunner
        let first = UUID(), second = UUID(), third = UUID(), predecessor = UUID()
        let attempt = UUID()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        func settle(_ turnIDs: [UUID], waitForAllUnprotected: Bool) -> (terminal: Bool, answeredUnprotected: Bool)? {
            Runner.settleCompletedTurnIDs(turnIDs, session: session, attemptID: attempt, waitForAllUnprotected: waitForAllUnprotected)
        }

        session.claudeExpectedTurnIDs = [first, second, third]
        let partial = try XCTUnwrap(settle([first, second], waitForAllUnprotected: true))
        XCTAssertFalse(partial.terminal, "A keyed answer waits for the run's other unprotected input")
        XCTAssertEqual(session.claudeExpectedTurnIDs, [third])
        XCTAssertEqual(settle([second, third], waitForAllUnprotected: true)?.terminal, true)
        XCTAssertNil(settle([third], waitForAllUnprotected: true), "A repeated answer is stale")

        session.claudeExpectedTurnIDs = [predecessor, first]
        session.claudeSupersedingProtectedTurnIDs = [predecessor]
        session.pendingSupersedingTurnCompletions = 1
        let predecessorOnly = try XCTUnwrap(settle([predecessor], waitForAllUnprotected: true))
        XCTAssertFalse(predecessorOnly.terminal, "A protected predecessor's answer doesn't end the run")
        XCTAssertFalse(predecessorOnly.answeredUnprotected, "Its outcome can't become the successor's")

        session.claudeExpectedTurnIDs = [predecessor, first]
        session.claudeSupersedingProtectedTurnIDs = [predecessor]
        session.pendingSupersedingTurnCompletions = 1
        XCTAssertEqual(settle([predecessor, first], waitForAllUnprotected: true)?.terminal, true)
        XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty)
        XCTAssertTrue(session.claudeSupersedingProtectedTurnIDs.isEmpty)
        XCTAssertEqual(session.pendingSupersedingTurnCompletions, 0)

        session.claudeExpectedTurnIDs = [first, second]
        XCTAssertEqual(
            settle([first], waitForAllUnprotected: false)?.terminal,
            true,
            "Positional settlement keeps ending the run at its first unprotected answer"
        )

        // A steer still pending for the attempt holds it once the answer's inputs are retired, so
        // the steer can still be answered. Steering for another attempt doesn't.
        let otherAttempt = UUID()
        let idleFlush = Task<Void, Never> {}
        let pendingSteering: [(label: String, queuedFor: UUID?, flushFor: UUID?, holds: Bool)] = [
            ("queued for this attempt", attempt, nil, true),
            ("being sent for this attempt", nil, attempt, true),
            ("queued for another attempt", otherAttempt, nil, false),
            ("being sent for another attempt", nil, otherAttempt, false)
        ]
        for row in pendingSteering {
            session.claudeExpectedTurnIDs = [first]
            session.pendingClaudeSteeringInstructions = row.queuedFor.map { [Self.steering(for: $0)] } ?? []
            session.claudeSteeringFlush = row.flushFor.map { .init(id: UUID(), attemptID: $0, task: idleFlush) }
            let settlement = try XCTUnwrap(settle([first], waitForAllUnprotected: true), row.label)
            XCTAssertEqual(settlement.terminal, !row.holds, row.label)
            XCTAssertTrue(settlement.answeredUnprotected, row.label)
            XCTAssertTrue(session.claudeExpectedTurnIDs.isEmpty, row.label)
        }
    }

    private static func steering(for attemptID: UUID) -> AgentModeViewModel.TabSession.ClaudeSteeringInstruction {
        AgentModeViewModel.TabSession.ClaudeSteeringInstruction(
            id: UUID(),
            targetRunID: UUID(),
            providerText: "steer",
            message: .init(
                optimisticUserItemID: nil,
                draftText: "steer",
                attachments: [],
                taggedFileAttachments: [],
                isFromAgentRun: false,
                binding: nil,
                workflowSelection: nil,
                targetRunAttemptID: attemptID
            ),
            createdAt: Date()
        )
    }

    // MARK: - Fixtures

    private struct Settlement: Equatable {
        let turnIDs: [UUID]
        let status: ClaudeNativeProcessSessionController.TurnStatus
    }

    private func makeController() -> ClaudeNativeProcessSessionController {
        // A fallback long enough that only an `idle` frame settles a deferred completion.
        ClaudeNativeProcessSessionController(
            runID: UUID(),
            tabID: UUID(),
            windowID: 1,
            workspacePath: nil,
            config: .discovery(commandName: "/usr/bin/false"),
            authoritativeTurnIdleFallbackSeconds: 600
        )
    }

    private func feed(_ payload: [String: Any], to controller: ClaudeNativeProcessSessionController) async throws {
        try await controller.test_handleInboundLine(JSONSerialization.data(withJSONObject: payload))
    }

    /// Shutting down finishes the event stream, so every event the controller emitted can be read.
    private func eventsAfterShutdown(of controller: ClaudeNativeProcessSessionController) async -> [ClaudeNativeProcessSessionController.Event] {
        await controller.shutdown()
        var events: [ClaudeNativeProcessSessionController.Event] = []
        for await event in await controller.events {
            events.append(event)
        }
        return events
    }

    private func settlements(in events: [ClaudeNativeProcessSessionController.Event]) -> [Settlement] {
        events.compactMap { event in
            switch event {
            case let .turnCompleted(turnID, status): Settlement(turnIDs: [turnID], status: status)
            case let .turnsCompleted(turnIDs, status): Settlement(turnIDs: turnIDs, status: status)
            default: nil
            }
        }
    }

    private func providerTurnStarts(in events: [ClaudeNativeProcessSessionController.Event]) -> [UUID] {
        events.compactMap { event in
            guard case let .providerTurnStarted(turnID) = event else { return nil }
            return turnID
        }
    }

    private func streamText(in events: [ClaudeNativeProcessSessionController.Event]) -> String {
        events.compactMap { event in
            guard case let .stream(result) = event else { return nil }
            return result.text ?? result.reasoning
        }.joined(separator: "\n")
    }

    private func sessionState(_ state: String) -> [String: Any] {
        ["type": "system", "subtype": "session_state_changed", "state": state]
    }

    private func lifecycle(_ state: String, _ inputID: UUID) -> [String: Any] {
        ["type": "command_lifecycle", "state": state, "command_uuid": inputID.uuidString]
    }

    private func hookBlockNotice(_ content: String) -> [String: Any] {
        [
            "type": "system",
            "subtype": "informational",
            "level": "notice",
            "content": content,
            "prevent_continuation": true,
            "prompt_submit_outcome": ["kind": "blocked_by_hook", "prompt_kept": false, "reason": "not now"]
        ]
    }

    private func errorRows(in events: [ClaudeNativeProcessSessionController.Event]) -> [String] {
        events.compactMap { event in
            guard case let .stream(result) = event, result.type == "error" else { return nil }
            return result.text
        }
    }

    private func approvalRequest() -> [String: Any] {
        [
            "type": "control_request",
            "request_id": "approval-1",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "ls"]]
        ]
    }

    private func initPayload(version: Any? = "2.1.292", capabilities: Any = ["msg_lifecycle_v1"]) -> [String: Any] {
        var payload: [String: Any] = ["type": "system", "subtype": "init", "capabilities": capabilities]
        if let version {
            payload["claude_code_version"] = version
        }
        return payload
    }

    private func matchingCorrelation() -> ClaudeNativeTurnCorrelation {
        var correlation = ClaudeNativeTurnCorrelation()
        correlation.observeInit(initPayload())
        return correlation
    }

    private func assistant(_ inputID: UUID? = nil, text: String = "working", model: String? = nil) -> [String: Any] {
        var message: [String: Any] = ["role": "assistant", "content": [["type": "text", "text": text]]]
        if let model {
            message["model"] = model
        }
        var payload: [String: Any] = ["type": "assistant", "message": message]
        if let inputID {
            payload["user_message_uuid"] = inputID.uuidString
        }
        return payload
    }

    private func result(_ inputIDs: [UUID]? = nil, text: String = "answer", windows: [String: Int]? = nil) -> [String: Any] {
        var payload: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "result": text]
        if let windows {
            payload["modelUsage"] = windows.mapValues { ["contextWindow": $0] }
        }
        if let inputIDs, let lastID = inputIDs.last {
            payload["user_message_uuids"] = inputIDs.map(\.uuidString)
            payload["user_message_uuid"] = lastID.uuidString
        }
        return payload
    }
}
