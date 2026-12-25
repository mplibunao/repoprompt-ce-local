import Foundation
@testable import RepoPromptClaudeCompatibleProvider
import XCTest

final class ClaudeSDKNDJSONTranslatorTests: XCTestCase {
    func testAssistantToolAndResultSmokePreservesUsageArgsAndStableInvocationID() throws {
        var translator = ClaudeSDKNDJSONTranslator(
            treatsToolResultErrorsAsHostOwned: { $0 == "mcp__RepoPromptCE__read_file" }
        )
        let line = jsonLine([
            "type": "assistant",
            "message": [
                "usage": [
                    "input_tokens": 7,
                    "output_tokens": 3,
                    "cache_read_input_tokens": 5,
                    "cache_creation_input_tokens": 2
                ],
                "content": [
                    ["type": "text", "text": "Hello"],
                    [
                        "type": "tool_use",
                        "id": "toolu_1",
                        "name": "mcp__RepoPromptCE__read_file",
                        "input": ["path": "Sources/App.swift"]
                    ]
                ]
            ]
        ])

        let results = translator.parseNDJSONLine(line)

        XCTAssertEqual(results.map(\.type), ["usage", "content", "tool_call"])
        guard results.count == 3 else { return }
        XCTAssertEqual(results[0].promptTokens, 7)
        XCTAssertEqual(results[0].completionTokens, 3)
        XCTAssertEqual(results[0].contextUsedTokens, 14)
        XCTAssertEqual(results[1].text, "Hello")
        XCTAssertEqual(results[2].toolName, "mcp__RepoPromptCE__read_file")
        let invocationID = try XCTUnwrap(results[2].toolInvocationID)
        XCTAssertEqual(try jsonObject(from: results[2].toolArgsJSON), ["path": "Sources/App.swift"])

        let resultLine = jsonLine([
            "type": "user",
            "message": [
                "content": [[
                    "type": "tool_result",
                    "tool_use_id": "toolu_1",
                    "content": [["type": "text", "text": "contents"]]
                ]]
            ]
        ])
        let toolResult = try XCTUnwrap(translator.parseNDJSONLine(resultLine).first)
        XCTAssertEqual(toolResult.type, "tool_result")
        XCTAssertEqual(toolResult.toolName, "mcp__RepoPromptCE__read_file")
        XCTAssertEqual(toolResult.toolOutput, "contents")
        XCTAssertEqual(toolResult.toolInvocationID, invocationID)
        XCTAssertNil(toolResult.toolIsError, "Host-owned tool result errors are tracked by the host completion handler, not inferred here.")
    }

    func testLifecycleAndStreamSmokeCoversSessionCancellationDeltaStopAndContextUsage() throws {
        var translator = ClaudeSDKNDJSONTranslator()

        let initResults = translator.parseNDJSONLine(jsonLine([
            "type": "system",
            "subtype": "init",
            "session_id": "claude-session-1"
        ]))
        XCTAssertEqual(initResults.map(\.type), [ClaudeProviderStreamResult.lifecycleType])
        XCTAssertEqual(translator.cliSessionID, "claude-session-1")

        let usage = translator.parseNDJSONLine(jsonLine([
            "type": "stream_event",
            "event": [
                "type": "message_start",
                "message": [
                    "usage": [
                        "inputTokens": 4,
                        "outputTokens": 0,
                        "cacheReadInputTokens": 6
                    ]
                ]
            ]
        ]))
        XCTAssertEqual(usage.first?.type, "usage")
        XCTAssertEqual(usage.first?.contextUsedTokens, 10)

        let delta = translator.parseNDJSONLine(jsonLine([
            "type": "stream_event",
            "event": [
                "type": "content_block_delta",
                "delta": ["type": "text_delta", "text": "partial"]
            ]
        ]))
        XCTAssertEqual(delta.first?.type, "content")
        XCTAssertEqual(delta.first?.text, "partial")

        let stop = translator.parseNDJSONLine(jsonLine([
            "type": "stream_event",
            "event": [
                "type": "message_delta",
                "delta": ["stop_reason": "end_turn"],
                "usage": ["input_tokens": 4, "output_tokens": 9]
            ]
        ]))
        XCTAssertEqual(stop.map(\.type), ["usage", "message_stop"])
        XCTAssertEqual(stop.last?.stopReason, "end_turn")

        let cancelled = translator.parseNDJSONLine(jsonLine([
            "type": "result",
            "subtype": "error_during_execution",
            "session_id": "claude-session-2",
            "is_error": true,
            "errors": ["Request was aborted by user"],
            "stop_reason": "cancelled",
            "usage": ["input_tokens": 11, "output_tokens": 0],
            "total_cost_usd": 0.12
        ]))
        XCTAssertEqual(cancelled.map(\.type), ["message_stop"])
        let cancelledStop = try XCTUnwrap(cancelled.first)
        XCTAssertEqual(cancelledStop.providerSessionID, "claude-session-2")
        XCTAssertEqual(cancelledStop.promptTokens, 11)
        XCTAssertEqual(cancelledStop.completionTokens, 0)
        XCTAssertEqual(cancelledStop.cost, 0.12)
        XCTAssertEqual(cancelledStop.stopReason, "cancelled")
        XCTAssertEqual(translator.cliSessionID, "claude-session-2")
    }

    func testBackgroundTasksChangedReportsLiveNonAmbientTasks() {
        var translator = ClaudeSDKNDJSONTranslator()
        // The entry Claude Code 2.1.304 sent for a backgrounded shell command, which has no
        // `ambient` key.
        let shell: [String: Any] = [
            "task_id": "b6gh9ra6z",
            "run_id": "0mvgkv0tj-d646b612",
            "task_type": "local_bash",
            "description": "Sleep for 900 seconds in background"
        ]
        let subagent: [String: Any] = ["task_id": "a3subagent", "task_type": "local_agent", "ambient": false]
        let monitor: [String: Any] = ["task_id": "m7monitor", "task_type": "monitor_ws", "ambient": true]

        let live = translator.parseNDJSONLine(jsonLine([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [shell, subagent, monitor],
            "uuid": "4f7c0a52-6a43-4d5e-9d1b-2f0e8c1b7a90",
            "session_id": "claude-session-1"
        ]))
        XCTAssertEqual(live.map(\.type), ["background_tasks_changed"])
        XCTAssertEqual(live.first?.text, "b6gh9ra6z\na3subagent")

        // Each event replaces the whole set, so an empty set must still be reported.
        let cleared = translator.parseNDJSONLine(jsonLine([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [Any](),
            "session_id": "claude-session-1"
        ]))
        XCTAssertEqual(cleared.map(\.type), ["background_tasks_changed"])
        XCTAssertEqual(cleared.first?.text, "")

        // An entry without a usable task ID still counts as live unless it is ambient.
        let unidentifiedTasks: [[String: Any]] = [
            ["task_type": "local_bash"],
            ["task_id": "  ", "task_type": "local_bash"],
            ["task_type": "monitor_ws", "ambient": true]
        ]
        let unidentified = translator.parseNDJSONLine(jsonLine([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": unidentifiedTasks
        ]))
        XCTAssertEqual(unidentified.map(\.type), ["background_tasks_changed"])
        XCTAssertEqual(unidentified.first?.text?.split(separator: "\n").count, 2, "entries without a task ID")

        // A payload with no `tasks` array says nothing about the set, so it yields no result.
        let missing = translator.parseNDJSONLine(jsonLine([
            "type": "system",
            "subtype": "background_tasks_changed",
            "session_id": "claude-session-1"
        ]))
        XCTAssertEqual(missing.map(\.type), [], "payload without a tasks array")
    }

    func testChildAgentFramesReportNoUsageStopOrCompactionForTheParent() {
        let usage: [String: Any] = ["input_tokens": 5000, "output_tokens": 10]
        let message: [String: Any] = ["usage": usage, "content": [["type": "text", "text": "output"]]]
        func streamEvent(_ event: [String: Any]) -> [String: Any] {
            ["type": "stream_event", "event": event]
        }
        let cases: [(label: String, frame: [String: Any], child: [String], main: [String])] = [
            ("compaction boundary", ["type": "system", "subtype": "compact_boundary"], [], ["system"]),
            ("response", ["type": "assistant", "message": message], ["content"], ["usage", "content"]),
            ("stream start", streamEvent(["type": "message_start", "message": ["usage": usage]]), [], ["usage"]),
            (
                "stream delta",
                streamEvent(["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": usage]),
                [],
                ["usage", "message_stop"]
            ),
            ("stream stop", streamEvent(["type": "message_stop"]), [], ["message_stop"]),
            (
                "stream text",
                streamEvent(["type": "content_block_delta", "delta": ["type": "text_delta", "text": "output"]]),
                ["content"],
                ["content"]
            )
        ]
        for testCase in cases {
            for parentKey in ["parent_tool_use_id", "parentToolUseId"] {
                var translator = ClaudeSDKNDJSONTranslator()
                var frame = testCase.frame
                frame[parentKey] = "toolu_child"
                XCTAssertEqual(translator.parseNDJSONLine(jsonLine(frame)).map(\.type), testCase.child, "child \(testCase.label), \(parentKey)")
                frame[parentKey] = NSNull()
                XCTAssertEqual(translator.parseNDJSONLine(jsonLine(frame)).map(\.type), testCase.main, "main \(testCase.label), \(parentKey)")
            }
        }
    }

    func testContextWindowComesFromTheSessionModelsOwnEntry() {
        func announced(_ model: String) -> [String: Any] {
            ["type": "system", "subtype": "init", "model": model]
        }
        func response(_ model: String) -> [String: Any] {
            ["type": "assistant", "message": ["model": model, "content": [Any]()]]
        }
        func child(_ frame: [String: Any]) -> [String: Any] {
            frame.merging(["parent_tool_use_id": "toolu_child"]) { _, new in new }
        }
        let streamedOpus: [String: Any] = [
            "type": "stream_event",
            "event": ["type": "message_start", "message": ["model": "claude-opus-4-5"]]
        ]
        let haiku = ["claude-haiku-4-5": 200_000]
        let mixed = ["claude-haiku-4-5": 200_000, "claude-opus-4-5[1m]": 1_000_000, "claude-sonnet-4-5": 200_000]
        let bothVariants = ["claude-opus-4-5": 200_000, "claude-opus-4-5[1m]": 1_000_000]
        let cases: [(label: String, frames: [[String: Any]], windows: [String: Int], expected: Int?)] = [
            ("a response's model among helpers", [response("claude-opus-4-5")], mixed, 1_000_000),
            ("only a helper's entry", [response("claude-opus-4-5")], haiku, nil),
            ("variants the response can't tell apart", [response("claude-opus-4-5")], bothVariants, nil),
            ("the variant the response names", [response("claude-opus-4-5[1m]")], bothVariants, 1_000_000),
            ("a live switch, then a late init", [announced("claude-haiku-4-5"), streamedOpus, announced("claude-haiku-4-5")], mixed, 1_000_000),
            (
                "child and placeholder models",
                [response("claude-opus-4-5"), child(response("claude-haiku-4-5")), response("<synthetic>")],
                mixed,
                1_000_000
            ),
            ("the announced variant", [announced("claude-opus-4-5[1m]"), child(announced("claude-haiku-4-5"))], bothVariants, 1_000_000),
            ("an announced model's only variant", [announced("claude-opus-4-5")], mixed, 1_000_000),
            ("a backend's own name for the announced model", [announced("opus")], ["glm-4.6": 200_000], 200_000),
            ("no entry for the announced model", [announced("claude-opus-4-1")], mixed, nil),
            ("no known model, one agreed window", [], ["a": 200_000, "b": 200_000], 200_000),
            ("no known model, conflicting windows", [], mixed, nil)
        ]
        for testCase in cases {
            var translator = ClaudeSDKNDJSONTranslator()
            for frame in testCase.frames {
                _ = translator.parseNDJSONLine(jsonLine(frame))
            }
            let result = translator.parseNDJSONLine(jsonLine([
                "type": "result",
                "subtype": "success",
                "modelUsage": testCase.windows.mapValues { ["contextWindow": $0] }
            ]))
            XCTAssertEqual(result.map(\.type), ["message_stop"], testCase.label)
            XCTAssertEqual(result.last?.modelContextWindow, testCase.expected, testCase.label)
        }
    }

    private func jsonObject(from jsonString: String?, file: StaticString = #filePath, line: UInt = #line) throws -> [String: String] {
        let value = try XCTUnwrap(jsonString, file: file, line: line)
        let data = Data(value.utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String], file: file, line: line)
    }

    private func jsonLine(_ object: [String: Any], file: StaticString = #filePath, line: UInt = #line) -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [])
        else {
            XCTFail("Invalid JSON fixture", file: file, line: line)
            return Data()
        }
        return data
    }
}
