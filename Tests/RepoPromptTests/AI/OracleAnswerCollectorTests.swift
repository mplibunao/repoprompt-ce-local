import Foundation
@testable import RepoPromptApp
import XCTest

final class OracleAnswerCollectorTests: XCTestCase {
    func testTheAnswerIsTheTextAfterTheLastToolCall() throws {
        let progress = text("Let me look.")
        let tool = AIStreamResult(type: "tool_call", text: nil, toolName: "run_command")
        let end = stop("end_turn")
        let cases: [(label: String, run: [AIStreamResult], text: String, outcome: AIProviderCompletionOutcome)] = [
            ("no tool call", [text("The "), text("answer."), end], "The answer.", .completed),
            ("progress text before tool calls", [progress, tool, text("One more."), tool, text("The answer."), end], "The answer.", .completed),
            ("a tool result after the answer began", [tool, text("The "), toolResult, text("answer."), end], "The answer.", .completed),
            (
                "the turn ends after a tool call",
                [text("The answer."), tool, text("\n"), end],
                "The answer.",
                .incomplete(reason: "the turn ended without an answer")
            ),
            ("the answer is cut off", [progress, tool, text("The ans"), stop("max_tokens")], "The ans", .incomplete(reason: "max_tokens")),
            ("cancelled before an answer", [progress, tool, stop("cancelled")], "Let me look.", .incomplete(reason: "cancelled")),
            ("the stream ends early", [text("The ans")], "The ans", .incomplete(reason: "stream_ended_without_terminal"))
        ]
        for testCase in cases {
            var collector = OracleAnswerCollector()
            for result in testCase.run {
                _ = try collector.take(result)
            }
            let completion = collector.completion()
            XCTAssertEqual(completion.text, testCase.text, testCase.label)
            XCTAssertEqual(completion.completionOutcome, testCase.outcome, testCase.label)
        }
    }

    func testProgressTextIsShownAsReasoning() throws {
        var collector = OracleAnswerCollector()
        XCTAssertNil(try collector.take(text("Let me look.")))

        let note = try XCTUnwrap(collector.take(AIStreamResult(type: "tool_call", text: nil, toolName: "run_command")))

        XCTAssertEqual(note.type, "reasoning")
        XCTAssertNil(note.text)
        XCTAssertEqual(note.reasoning, "Let me look.\n\n[run_command]\n\n")
    }

    private let toolResult = AIStreamResult(type: "tool_result", text: nil, toolName: "run_command", toolOutput: "output")

    private func text(_ text: String) -> AIStreamResult {
        AIStreamResult(type: "content", text: text)
    }

    private func stop(_ reason: String) -> AIStreamResult {
        AIStreamResult(type: "message_stop", text: nil, stopReason: reason)
    }
}
