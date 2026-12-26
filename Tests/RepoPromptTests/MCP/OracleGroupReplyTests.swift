import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class OracleGroupReplyTests: XCTestCase {
    private let path = "/tmp/three oracles.md"

    func testSingleOracleKeepsItsReplyAndExport() throws {
        let reply = ChatSendReply(chatId: UUID(), shortId: "one", mode: "plan", response: "Answer", errors: nil)
        let value = reply.toMCPValue()
        let request = OracleExportRequest(sourceTool: "oracle_send", mode: "plan", message: "Ask", chatID: "one", response: reply.response)
        XCTAssertEqual(text("oracle_send", value), "## Chat Send ✅\n- **Chat**: `one` | **Mode**: plan\n\n### Response\nAnswer")
        XCTAssertEqual(AgentOracleExport.oracleMarkdown(request: request), "# Oracle Plan\n\nAnswer")
        let literal = try String(decoding: JSONEncoder().encode(path), as: UTF8.self)
        XCTAssertEqual(AgentOracleExport.instruction(path: path, oracleLaneCount: 1), """
        Read the Oracle export with `read_file` using `{"path": \(literal)}`. Use this exact absolute `path` value verbatim without shortening or rewriting it, and use the file as planning context for this task.
        """)
        XCTAssertNil(ToolOutputFormatter.formatOracleGroup(value: .object(["oracle_results": .array([value])]), heading: nil))
    }

    func testDirectRepliesAndExportKeepEveryLaneInOrder() throws {
        let group = try makeGroup()
        let reply = makeReply(group)
        let request = OracleExportRequest(
            sourceTool: "oracle_send", mode: "review", message: "Ask", chatID: "a", response: "First answer", groupResult: group
        )
        let file = AgentOracleExport.oracleMarkdown(request: request)
        let preamble = try XCTUnwrap(text("oracle_send", reply.toMCPValue()).components(separatedBy: "\n\n## Chat Send").first)
        XCTAssertTrue(file.hasPrefix("# Oracle Review\n\n" + preamble))
        XCTAssertTrue(preamble.contains("**3 Oracles asked, 2 answered**"))
        XCTAssertTrue(preamble.contains("failed (partial), chat ID `b`"))
        var fields = try XCTUnwrap(contextResult(reply, prompt: "Task").objectValue)
        fields["oracle_export_path"] = .string(path)
        let context = Value.object(fields)
        for output in [file, text("oracle_send", reply.toMCPValue()), text("ask_oracle", reply.toMCPValue()), text("context_builder", context)] {
            assertOnceInOrder([
                "**3 Oracles asked", "Lanes (3):", "Saved late.", "### Oracle 1", "First answer",
                "### Oracle 2", "Unfinished", "Error [timeout]: Timed out.", "### Oracle 3", "Last answer"
            ], in: output)
            XCTAssertTrue(output.hasSuffix("\nEnd of Oracle group: 3 lanes above."))
        }
        assertOnceInOrder(
            [
                "Lanes (3):", "## Final Prompt", "## Selection", "## Code Review", "Last answer", "Continue here.",
                "### Oracle export", "The file contains 3 independent Oracle lanes", "\nEnd of Oracle group:"
            ],
            in: text("context_builder", context)
        )
    }

    func testShortReplyPutsThePathFirstAndLeavesAllAnswersInTheFile() throws {
        let reply = try makeReply(makeGroup())
        let instruction = AgentOracleExport.instruction(path: path, oracleLaneCount: 3)
        let export = OracleExportFile(path: path, instruction: instruction)
        let prompt = String(repeating: "x", count: 99048)
        XCTAssertEqual(TokenCalculationService.estimateTokens(for: prompt), 26000)
        let context = contextResult(reply, prompt: prompt, type: "question")
        XCTAssertTrue(ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: "context_builder", value: context))
        XCTAssertFalse(ToolOutputFormatter.oracleGroupExceedsReplyLimit(toolName: "oracle_send", value: reply.toMCPValue()))
        for (tool, full) in [("oracle_send", reply.toMCPValue()), ("context_builder", context)] {
            let short = ToolOutputFormatter.shortenedOracleGroup(value: full, export: export)
            let output = text(tool, short)
            let raw = ToolOutputFormatter.rawJSONString(short)
            XCTAssertTrue(output.hasPrefix("The answers from 3 Oracles are too long for one reply, so they are in `\(path)`.\n\(instruction)"))
            assertOnceInOrder([instruction, "**3 Oracles asked, 2 answered**", "chat ID `a`", "chat ID `b`", "chat ID `c`", "Saved late."], in: output)
            for omitted in ["First answer", "Last answer", "Unfinished", "partial_response", "(partial)", "Read every lane", "End of Oracle group:"] {
                XCTAssertFalse(raw.contains(omitted) || output.contains(omitted), omitted)
            }
            if tool == "context_builder" {
                XCTAssertTrue(output.contains(prompt))
                XCTAssertTrue(output.hasSuffix("Continue here."))
                let dto = try XCTUnwrap(short.decode(ToolResultDTOs.ContextBuilderDTO.self))
                XCTAssertEqual(dto.plan?.oracleResults?.map(\.status), ["completed", "failed", "completed"])
            }
        }
    }

    private func makeGroup() throws -> OracleGroupResult {
        let lanes = ["a", "b", "c"].enumerated().map { OracleLane(laneIndex: $0.offset, chatID: $0.element, modelID: "model") }
        return try OracleGroupResult(groupID: UUID(), oracleResults: [
            XCTUnwrap(OracleLaneResult(lane: lanes[0], response: "First answer")),
            OracleLaneResult(lane: lanes[1], error: .init(code: .timeout, message: "Timed out.", partialResponse: "Unfinished")),
            XCTUnwrap(OracleLaneResult(lane: lanes[2], response: "Last answer"))
        ], warnings: [.init(code: "note", message: "Saved late.")])
    }

    private func makeReply(_ group: OracleGroupResult) -> ChatSendReply {
        ChatSendReply(chatId: UUID(), shortId: "a", mode: "review", response: "First answer", errors: nil, oracleGroup: group)
    }

    private func contextResult(_ reply: ChatSendReply, prompt: String, type: String = "review") -> Value {
        ContextBuilderToolResult(
            tabID: "context", status: "completed", prompt: prompt, fileCount: 1, totalTokens: 100,
            userTotalTokens: nil, tokenNote: nil, tokenBudget: nil, promptMode: nil, agent: nil, model: nil,
            planningModel: nil, selection: "File.swift", responseType: type,
            plan: type == "review" ? nil : reply, review: type == "review" ? reply : nil,
            followUpHint: "Continue here.", oracleExportPath: nil, oracleExportInstruction: nil
        ).toMCPValue()
    }

    private func text(_ tool: String, _ value: Value) -> String {
        ToolOutputFormatter.buildContentBlocks(toolName: tool, args: [:], result: value, emitResources: false).compactMap { block in
            guard case let .text(text, _, _) = block else { return nil }
            return text
        }.joined()
    }

    private func assertOnceInOrder(_ parts: [String], in text: String, line: UInt = #line) {
        var start = text.startIndex
        for part in parts {
            guard let range = text.range(of: part, range: start ..< text.endIndex) else {
                return XCTFail("Missing or out of order: \(part)", line: line)
            }
            XCTAssertNil(text.range(of: part, range: range.upperBound ..< text.endIndex), "Duplicate: \(part)", line: line)
            start = range.upperBound
        }
    }
}
