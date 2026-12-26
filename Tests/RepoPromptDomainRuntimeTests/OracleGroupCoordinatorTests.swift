import Foundation
import MCP
@testable import RepoPromptDomainRuntime
import XCTest

final class OracleGroupCoordinatorTests: XCTestCase {
    func testLanesRunAtTheSameTimeAndReturnInLaneOrder() async throws {
        let groupID = UUID()
        let activity = LaneActivity()
        let lanes = [makeLane(0, model: "model-a"), makeLane(1, model: "model-b"), makeLane(2, model: "model-a")]

        let result = try await OracleGroupCoordinator.run(groupID: groupID, lanes: lanes) { lane in
            await activity.recordStart(lane)
            try await activity.wait { $0.started.count == 3 && $0.finished.count == 2 - lane.laneIndex }
            await activity.recordFinish(lane)
            return "answer in \(lane.chatID)"
        }

        let started = await activity.started
        let finished = await activity.finished
        XCTAssertEqual(started.sorted(), ["chat-0", "chat-1", "chat-2"])
        XCTAssertEqual(finished, ["chat-2", "chat-1", "chat-0"])
        XCTAssertEqual(result.groupID, groupID)
        XCTAssertEqual(result.oracleResults.map(\.chatID), ["chat-0", "chat-1", "chat-2"])
        XCTAssertEqual(result.oracleResults.map(\.modelID), ["model-a", "model-b", "model-a"])
        XCTAssertEqual(
            result.oracleResults.map(\.response),
            ["answer in chat-0", "answer in chat-1", "answer in chat-2"]
        )
    }

    func testInvalidLaneListsStartNoOperationAndAreRefusedWhenDecoded() async throws {
        let cases: [(name: String, lanes: [OracleLane])] = [
            ("one lane", [makeLane(0)]),
            ("six lanes", (0 ..< 6).map { makeLane($0) }),
            ("repeated chat ID", [makeLane(0), makeLane(1, chatID: "chat-0")]),
            ("chat IDs equal after trimming", [makeLane(0), makeLane(1, chatID: " chat-0\n")]),
            ("empty chat ID", [makeLane(0, chatID: ""), makeLane(1)]),
            ("blank chat ID", [makeLane(0), makeLane(1, chatID: " \n")]),
            ("indexes out of order", [makeLane(1), makeLane(0)]),
            ("indexes that skip one", [makeLane(0), makeLane(2)])
        ]
        for (name, lanes) in cases {
            let activity = LaneActivity()
            do {
                _ = try await OracleGroupCoordinator.run(groupID: UUID(), lanes: lanes) { lane in
                    await activity.recordStart(lane)
                    return "answer"
                }
                XCTFail("\(name): expected the run to be refused")
            } catch {
                XCTAssertEqual(error as? OracleGroupContractError, .invalidLanes, name)
            }
            let started = await activity.started
            XCTAssertEqual(started, [], name)

            XCTAssertThrowsError(try decodeAnsweredGroup(lanes), name) {
                XCTAssertEqual($0 as? OracleGroupContractError, .invalidLanes, name)
            }
        }
    }

    func testDecodingRefusesAGroupThatContradictsItself() throws {
        let lanes = [makeLane(0), makeLane(1)]
        XCTAssertEqual(try decodeAnsweredGroup(lanes).status, .completed)

        let timeout: Value = ["code": "timeout", "message": "no output"]
        let laneCases: [(name: String, changes: [String: Value])] = [
            ("completed without a response", ["response": .null]),
            ("failed without an error", ["response": .null, "status": "failed"]),
            ("both a response and an error", ["error": timeout, "status": "failed"]),
            ("a status that doesn't match the error", ["response": .null, "error": timeout]),
            ("a role that doesn't match the index", ["role": "primary"])
        ]
        for (name, changes) in laneCases {
            XCTAssertThrowsError(try decodeAnsweredGroup(lanes, lastLaneChanges: changes), name) {
                XCTAssertEqual($0 as? OracleGroupContractError, .invalidLaneResult(1), name)
            }
        }

        let groupCases: [(name: String, changes: [String: Value])] = [
            ("a count that doesn't match the lanes", ["oracle_count": 3]),
            ("a status that doesn't match the lanes", ["status": "partial_failure"])
        ]
        for (name, changes) in groupCases {
            XCTAssertThrowsError(try decodeAnsweredGroup(lanes, groupChanges: changes), name) {
                XCTAssertEqual($0 as? OracleGroupContractError, .invalidGroupResult, name)
            }
        }
    }

    func testGroupStatusAndTopLevelAnswerComeFromTheLanesAndNotFromWarnings() async throws {
        let failed = OracleLaneErrorCode.providerFailed
        let cases: [(name: String, laneErrors: [OracleLaneErrorCode?], status: OracleGroupStatus)] = [
            ("all answered", [nil, nil], .completed),
            ("another lane failed", [nil, failed], .partialFailure),
            ("another lane was cancelled", [nil, .cancelled], .partialFailure),
            ("the primary failed", [failed, nil], .failed),
            ("no lane answered", [failed, .cancelled], .failed)
        ]
        for (name, laneErrors, status) in cases {
            var result = try await OracleGroupCoordinator.run(
                groupID: UUID(),
                lanes: [makeLane(0), makeLane(1)]
            ) { lane in
                if let code = laneErrors[lane.laneIndex] {
                    throw OracleLaneFailure(code: code, message: "no answer")
                }
                return "answer in \(lane.chatID)"
            }
            XCTAssertEqual(result.status, status, name)
            XCTAssertEqual(result.warnings, [], name)

            result.warnings = [OracleGroupWarning(code: "result_not_saved", message: "No result saved for Oracle 2.")]
            XCTAssertEqual(try encodedAndDecoded(result), result, name)

            let fields = OracleGroupMCPCodec.groupFields(result)
            XCTAssertEqual(fields["status"], .string(status.rawValue), name)
            XCTAssertEqual(fields["chat_id"], "chat-0", name)
            XCTAssertEqual(fields["response"], laneErrors[0] == nil ? "answer in chat-0" : nil, name)
        }
    }

    func testAlreadyCancelledRunStartsNoLane() async throws {
        let lanes = [makeLane(0), makeLane(1)]
        let activity = LaneActivity()
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OracleGroupCoordinator.run(groupID: UUID(), lanes: lanes) { lane in
                await activity.recordStart(lane)
                return "unexpected answer"
            }
        }

        let result = try await run.value
        let started = await activity.started
        XCTAssertEqual(started, [])
        XCTAssertEqual(result.oracleResults.map(\.status), [.cancelled, .cancelled])
    }

    func testCancellingTheRunKeepsAnswersAndCancelsEveryOtherLane() async throws {
        let activity = LaneActivity()
        let lanes = (0 ..< 4).map { makeLane($0) }
        let run = Task {
            try await OracleGroupCoordinator.run(groupID: UUID(), lanes: lanes) { lane in
                await activity.recordStart(lane)
                if lane.laneIndex == 0 {
                    await activity.recordFinish(lane)
                    return "finished before the cancellation"
                }
                try await activity.wait { _ in Task.isCancelled }
                switch lane.laneIndex {
                case 1: return nil
                case 2: throw OracleLaneFailure(
                        code: .providerFailed,
                        message: "stream ended early",
                        partialResponse: "partial text"
                    )
                default: return "finished during the cancellation"
                }
            }
        }
        try await activity.wait { $0.started.count == 4 && $0.finished == ["chat-0"] }
        run.cancel()
        let result = try await run.value

        XCTAssertEqual(result.status, .partialFailure)
        XCTAssertEqual(result.oracleResults.map(\.status), [.completed, .cancelled, .cancelled, .completed])
        XCTAssertEqual(
            result.oracleResults.map(\.response),
            ["finished before the cancellation", nil, nil, "finished during the cancellation"]
        )
        XCTAssertEqual(result.oracleResults.map(\.error?.code), [nil, .cancelled, .cancelled, nil])
        XCTAssertEqual(result.oracleResults.map(\.error?.partialResponse), [nil, nil, "partial text", nil])
    }

    func testEachWayToEndWithoutAnAnswerGetsItsOwnCode() async throws {
        let outcomes: [@Sendable () throws -> String?] = [
            { " \n\t" },
            { nil },
            { throw OracleLaneFailure(code: .timeout, message: "no output for 10 minutes", partialResponse: "partial") },
            { throw UncodedError(errorDescription: "the provider's own message") },
            { throw CancellationError() }
        ]
        let result = try await OracleGroupCoordinator.run(
            groupID: UUID(),
            lanes: outcomes.indices.map { makeLane($0) }
        ) { try outcomes[$0.laneIndex]() }

        XCTAssertEqual(
            result.oracleResults.map(\.error?.code),
            [.emptyResponse, .emptyResponse, .timeout, .providerFailed, .cancelled]
        )
        XCTAssertEqual(result.oracleResults.map(\.status), [.failed, .failed, .failed, .failed, .cancelled])
        XCTAssertEqual(result.oracleResults.map(\.error?.partialResponse), [nil, nil, "partial", nil, nil])
        XCTAssertEqual(result.oracleResults[2].error?.message, "no output for 10 minutes")
        XCTAssertEqual(result.oracleResults[3].error?.message, "the provider's own message")
    }

    func testLaneErrorsReplaceBlankMessagesAndLimitOnlyUncodedErrors() async throws {
        let prefix = String(repeating: "é", count: 512)
        let longMessage = prefix + "end"
        let result = try await OracleGroupCoordinator.run(
            groupID: UUID(),
            lanes: (0 ..< 4).map { makeLane($0) }
        ) { lane in
            switch lane.laneIndex {
            case 0: throw OracleLaneFailure(code: .timeout, message: " \n")
            case 1: throw UncodedError(errorDescription: "  ")
            case 2: throw OracleLaneFailure(code: .providerFailed, message: longMessage)
            default: throw UncodedError(errorDescription: longMessage)
            }
        }

        XCTAssertEqual(result.oracleResults.map(\.error?.message), [
            "Oracle lane failed.", "Oracle lane failed.", longMessage, prefix
        ])
    }

    func testPartialTextIsKeptUnchangedAndOnlyUnderTheLanesError() async throws {
        let groupID = UUID()
        let result = try await OracleGroupCoordinator.run(
            groupID: groupID,
            lanes: [
                makeLane(0, provider: "codex", model: "model-a"),
                makeLane(1, model: "model-b"),
                makeLane(2, model: "model-c")
            ]
        ) { lane in
            switch lane.laneIndex {
            case 0: throw OracleLaneFailure(code: .timeout, message: "no output", partialResponse: "partial text")
            case 1: return "answer"
            default: throw OracleLaneFailure(code: .providerFailed, message: "stream ended", partialResponse: " \n")
            }
        }

        XCTAssertEqual(OracleGroupMCPCodec.groupFields(result), [
            "oracle_group_id": .string(groupID.uuidString),
            "chat_id": "chat-0",
            "status": "failed",
            "oracle_count": 3,
            "oracle_results": [
                [
                    "lane_index": 0,
                    "role": "primary",
                    "chat_id": "chat-0",
                    "provider_id": "codex",
                    "model_id": "model-a",
                    "status": "failed",
                    "error": ["code": "timeout", "message": "no output", "partial_response": "partial text"]
                ],
                [
                    "lane_index": 1,
                    "role": "additional",
                    "chat_id": "chat-1",
                    "model_id": "model-b",
                    "status": "completed",
                    "response": "answer"
                ],
                [
                    "lane_index": 2,
                    "role": "additional",
                    "chat_id": "chat-2",
                    "model_id": "model-c",
                    "status": "failed",
                    "error": ["code": "provider_failed", "message": "stream ended", "partial_response": " \n"]
                ]
            ]
        ])
        let decoded = try encodedAndDecoded(result)
        XCTAssertEqual(decoded.oracleResults.map(\.response), [nil, "answer", nil])
        XCTAssertEqual(decoded.oracleResults.map(\.error?.partialResponse), ["partial text", nil, " \n"])
    }

    func testFirstBlockCountsAnswersAndListsEveryLaneAndWarning() throws {
        let partial = OracleLaneError(code: .timeout, message: "no output", partialResponse: "partial text")
        let blankPartial = OracleLaneError(code: .providerFailed, message: "stream ended", partialResponse: " \n")
        let result = try OracleGroupResult(
            groupID: UUID(),
            oracleResults: [
                XCTUnwrap(OracleLaneResult(lane: makeLane(0, model: "model-a"), response: "answer")),
                OracleLaneResult(lane: makeLane(1, model: "model-b"), error: partial),
                OracleLaneResult(lane: makeLane(2, model: "model-a"), error: blankPartial)
            ],
            warnings: [OracleGroupWarning(code: "result_not_saved", message: "No result saved for Oracle 2.")]
        )

        let lanes = result.oracleResults.map { lane in
            OracleGroupDeliveryContract.Lane(
                laneIndex: lane.laneIndex,
                modelID: lane.modelID,
                chatID: lane.chatID,
                status: lane.status,
                isPartial: lane.error?.hasReadablePartialResponse == true
            )
        }
        let block = try XCTUnwrap(OracleGroupDeliveryContract.preamble(lanes: lanes, warnings: result.warnings))
        let lines = block.components(separatedBy: "\n")

        XCTAssertEqual(lines.first, "**3 Oracles asked, 1 answered**")
        XCTAssertTrue(block.contains(OracleGroupDeliveryContract.defaultReconciliationGuidance))
        let marker = try XCTUnwrap(OracleGroupDeliveryContract.endMarker(laneCount: 3))
        XCTAssertTrue(lines.contains { $0.hasPrefix("- Read every lane") && $0.contains(marker) })
        XCTAssertEqual(lines.suffix(6), [
            "Lanes (3):",
            "- Oracle 1 (primary): `model-a`, completed, chat ID `chat-0`",
            "- Oracle 2: `model-b`, failed (partial), chat ID `chat-1`",
            "- Oracle 3: `model-a`, failed, chat ID `chat-2`",
            "",
            "No result saved for Oracle 2."
        ])

        let short = OracleGroupDeliveryContract.preamble(
            lanes: lanes,
            warnings: result.warnings,
            includeReadEveryLane: false
        )
        XCTAssertEqual(short, lines.filter { !$0.hasPrefix("- Read every lane") }.joined(separator: "\n"))
    }

    private func makeLane(
        _ index: Int,
        chatID: String? = nil,
        provider: String? = nil,
        model: String = "model"
    ) -> OracleLane {
        OracleLane(laneIndex: index, chatID: chatID ?? "chat-\(index)", providerID: provider, modelID: model)
    }

    private func encodedAndDecoded(_ result: OracleGroupResult) throws -> OracleGroupResult {
        try JSONDecoder().decode(OracleGroupResult.self, from: JSONEncoder().encode(result))
    }

    /// Decodes hand-written fields, because an invalid group can't be built and then encoded.
    private func decodeAnsweredGroup(
        _ lanes: [OracleLane],
        groupChanges: [String: Value] = [:],
        lastLaneChanges: [String: Value] = [:]
    ) throws -> OracleGroupResult {
        var results: [[String: Value]] = lanes.map { lane in
            [
                "lane_index": .int(lane.laneIndex),
                "role": lane.laneIndex == 0 ? "primary" : "additional",
                "chat_id": .string(lane.chatID),
                "model_id": .string(lane.modelID),
                "status": "completed",
                "response": "answer"
            ]
        }
        results[results.count - 1].merge(lastLaneChanges) { $1 }
        let fields: [String: Value] = [
            "oracle_group_id": .string(UUID().uuidString),
            "status": "completed",
            "oracle_count": .int(lanes.count),
            "oracle_results": .array(results.map(Value.object))
        ]
        let data = try JSONEncoder().encode(Value.object(fields.merging(groupChanges) { $1 }))
        return try JSONDecoder().decode(OracleGroupResult.self, from: data)
    }
}

/// Records which lanes started and finished, by chat ID, and lets a lane or the test wait for a state.
private actor LaneActivity {
    private struct TimeLimitReached: Error {}

    private(set) var started: [String] = []
    private(set) var finished: [String] = []

    func recordStart(_ lane: OracleLane) {
        started.append(lane.chatID)
    }

    func recordFinish(_ lane: OracleLane) {
        finished.append(lane.chatID)
    }

    /// Yields until `condition` holds. The time limit only turns a hang into a failure.
    func wait(until condition: @Sendable (isolated LaneActivity) -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(self) {
            guard ContinuousClock.now < deadline else { throw TimeLimitReached() }
            await Task.yield()
        }
    }
}

private struct UncodedError: LocalizedError {
    let errorDescription: String?
}
