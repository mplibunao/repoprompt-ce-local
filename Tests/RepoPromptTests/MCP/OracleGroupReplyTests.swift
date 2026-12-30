import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

final class OracleGroupReplyTests: XCTestCase {
    private let path = "/tmp/three oracles.md"

    func testSingleOracleKeepsItsReplyAndExport() async throws {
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

        let result = contextPayload(reply, prompt: "Task", type: "plan")
        do {
            _ = try await result.deliveredValue(exportResponse: true, requireOwnership: {}) { _, _, _ in throw CocoaError(.fileWriteUnknown) }
            XCTFail("Single-Oracle export failure was ignored")
        } catch CocoaError.fileWriteUnknown {}
    }

    func testAReplyShowsItsHintOnce() throws {
        let hint = "This run started a new Oracle chat."
        func withHint(_ reply: ChatSendReply) throws -> Value {
            var fields = try XCTUnwrap(reply.toMCPValue().objectValue)
            fields["follow_up_hint"] = .string(hint)
            return .object(fields)
        }
        let single = ChatSendReply(chatId: UUID(), shortId: "one", mode: "chat", response: "Answer", errors: nil)
        try assertOnceInOrder(["Answer\n\n> 💡 \(hint)"], in: text("ask_oracle", withHint(single)))

        let group = try withHint(makeReply(makeGroup()))
        assertOnceInOrder(["Last answer", hint, "End of Oracle group:"], in: text("ask_oracle", group))
        let export = OracleExportFile(path: path, instruction: AgentOracleExport.instruction(path: path, oracleLaneCount: 3))
        let short = ToolOutputFormatter.shortenedOracleGroup(value: group, export: export)
        XCTAssertEqual(short.objectValue?["follow_up_hint"]?.stringValue, hint)
        assertOnceInOrder([export.instruction, "Lanes (3):", hint], in: text("ask_oracle", short))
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
                "Lanes (3):", "- Discovery agent: Codex CLI, model `gpt-5.6-sol-low`", "## Final Prompt", "## Selection", "## Code Review", "Last answer", "Continue here.",
                "### Oracle export", "The file contains 3 independent Oracle lanes", "\nEnd of Oracle group:"
            ],
            in: text("context_builder", context)
        )
    }

    func testContextBuilderContinuesFromTheFailedPrimaryAndExportsEveryLane() async throws {
        let reply = try makeReply(makeGroup(answers: [nil, "Other answer", "Last answer"]))
        let arguments = #"{"chat_id":"a","message":"<message>"}"#
        for (mode, tool) in [("plan", "oracle_send"), ("review", "ask_oracle, from this same agent session in this tab")] {
            let result = contextPayload(reply, prompt: "Task", type: mode, managed: mode == "review")
            let hint = "Continue this \(mode) conversation with all 3 Oracles using \(tool): \(arguments)"
            let value = try await result.deliveredValue(exportResponse: true, requireOwnership: {}) { exportMode, id, file in
                XCTAssertEqual(exportMode, mode)
                XCTAssertEqual(id, "a")
                assertOnceInOrder(["Unfinished", "Other answer", "Last answer", hint, "End of Oracle group:"], in: file)
                return path
            }
            let fields = try XCTUnwrap(value.objectValue)
            let group = try XCTUnwrap(fields[mode]?.objectValue)
            XCTAssertEqual(group["status"], .string("failed"))
            XCTAssertNil(group["response"])
            XCTAssertEqual(group["chat_id"], .string("a"))
            XCTAssertEqual(fields["follow_up_hint"], .string(hint))
            XCTAssertEqual(fields["oracle_export_path"], .string(path))
            XCTAssertTrue(text("context_builder", value).contains("Last answer"))
        }
    }

    func testContextBuilderShortensOnlyAfterOneSuccessfulExportOfTheWholeReply() async throws {
        let reply = try makeReply(makeGroup())
        let large = contextPayload(reply, prompt: String(repeating: "x", count: 99048), type: "question")
        let full = large.toMCPValue()
        for flag in [nil, true] as [Bool?] {
            var files: [String] = []
            let value = try await large.deliveredValue(exportResponse: flag, requireOwnership: {}) { _, _, file in
                files.append(file)
                return path
            }
            XCTAssertEqual(files, [text("context_builder", full)])
            XCTAssertTrue(text("context_builder", value).hasPrefix("The answers from 3 Oracles are too long for one reply, so they are in `\(path)`."))
            XCTAssertFalse(ToolOutputFormatter.rawJSONString(value).contains("Last answer"))
            let fallback = try await large.deliveredValue(exportResponse: flag, requireOwnership: {}) { _, _, _ in throw CocoaError(.fileWriteUnknown) }
            XCTAssertEqual(fallback, full)
        }
        let small = contextPayload(reply, prompt: "Task", type: "review")
        for (result, flag) in [(large, false), (small, nil)] as [(ContextBuilderToolResult, Bool?)] {
            let value = try await result.deliveredValue(exportResponse: flag, requireOwnership: {}) { _, _, _ in
                XCTFail("Unexpected export")
                return path
            }
            XCTAssertEqual(value, result.toMCPValue())
        }
    }

    func testGroupExportRequiresAnActiveCallThatStillOwnsTheTab() async throws {
        let result = try contextPayload(makeReply(makeGroup()), prompt: "Task", type: "plan")
        let replaced = NSError(domain: "DiscoverAgent", code: 4)
        do {
            _ = try await result.deliveredValue(exportResponse: true, requireOwnership: { throw replaced }) { _, _, _ in
                throw CocoaError(.fileWriteUnknown)
            }
            XCTFail("Returned answers for a replaced call")
        } catch let error as NSError where error == replaced {}

        for write in [Result<String, CocoaError>.success(path), .failure(CocoaError(.fileWriteUnknown))] {
            let outcome = await Task {
                try await result.deliveredValue(exportResponse: true, requireOwnership: {}) { _, _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try write.get()
                }
            }.result
            XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    func testOnlyAReducedRosterChangesTheSingleOracleHint() {
        var reply = ChatSendReply(chatId: UUID(), shortId: "one", mode: "chat", response: "Answer", errors: nil)
        let hint = #"Continue this question conversation with ask_oracle: {"chat_id":"one","message":"<message>"}"#
        XCTAssertEqual(ContextBuilderToolResult.continuationHint(for: reply, mode: "question", managed: true), hint)
        reply.reducedToPrimaryForInactiveWorkspace = true
        let note = "Only the primary Oracle answered, because the target workspace isn't the one open in this window."
        XCTAssertEqual(ContextBuilderToolResult.continuationHint(for: reply, mode: "question", managed: true), note + " " + hint)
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
                XCTAssertEqual(contextBuilderAnswerCount(for: dto), "2 of 3 Oracles answered")
            }
        }
    }

    func testContextBuilderCardKeepsThisCallsAnswersAfterAnotherTurnAndReload() throws {
        let groupID = UUID()
        let first = try makeReply(makeGroup(answers: [nil, "Second", "Third"], groupID: groupID))
        let next = try makeReply(makeGroup(answers: ["Primary", nil, nil], groupID: groupID))
        let none = try makeReply(makeGroup(answers: [nil, nil, nil]))
        for type in ["plan", "question", "review"] {
            let result = contextResult(first, prompt: "Task", type: type)
            let wrapped = Value.object(["status": .string("completed"), "rawOutput": result])
            for (value, chat, count, status) in [
                (result, "b", 2, "failed"), (contextResult(next, prompt: "More", type: type), "a", 1, "warning"),
                (contextResult(none, prompt: "Retry", type: type), "a", 0, "failed"), (wrapped, "b", 2, "failed")
            ] {
                let item = toolResult("context_builder", value)
                let saved = try XCTUnwrap(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: item))
                let restored = AgentChatItem(kind: .toolResult, text: "", toolName: item.toolName, toolResultJSON: saved.resultJSON)
                for card in [item, restored] {
                    let dto = contextBuilderResultDTO(for: card)
                    XCTAssertEqual(contextBuilderFollowUpChatID(for: dto), chat, type)
                    XCTAssertEqual(contextBuilderAnswerCount(for: dto), "\(count) of 3 Oracles answered", type)
                    XCTAssertEqual(ToolResultStatusResolver.oracleGroupStatus(for: card) ?? dto?.status, status, type)
                }
            }
        }
    }

    func testSavedGroupKeepsCountsAndTheChatToOpenAfterRepeatedSaves() throws {
        let answer = String(repeating: "Long answer", count: 250)
        let group = try makeGroup(answers: [nil, answer, nil, answer, answer])
        let reply = makeReply(group)
        let direct = reply.toMCPValue()
        XCTAssertNil(direct.objectValue?["response"])
        let context = contextResult(reply, prompt: "Task")
        let export = OracleExportFile(path: path, instruction: AgentOracleExport.instruction(path: path, oracleLaneCount: 5))
        for (name, value, expectedChat) in [
            ("oracle_send", direct, "a"),
            ("ask_oracle", ToolOutputFormatter.shortenedOracleGroup(value: direct, export: export), "a"),
            ("context_builder", context, "b")
        ] {
            let item = toolResult(name, value)
            let summary = try XCTUnwrap(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: item))
            XCTAssertLessThan(summary.resultJSON.utf8.count, 2048)
            XCTAssertFalse(summary.resultJSON.contains("Long answer") || summary.resultJSON.contains("Unfinished"))
            let object = try JSONDecoder().decode(Value.self, from: Data(summary.resultJSON.utf8))
            let saved = try XCTUnwrap((object.objectValue?["review"] ?? object).objectValue)
            XCTAssertEqual(saved["chat_id"], .string(expectedChat), name)
            XCTAssertEqual(saved["oracle_count"], .int(5), name)
            XCTAssertEqual(saved["oracle_completed_count"], .int(3), name)
            XCTAssertEqual(saved["has_response"], .bool(true), name)
            let again = AgentToolResultPersistencePolicy.persistedToolResultSummary(for: toolResult(name, object))
            XCTAssertEqual(again?.resultJSON, summary.resultJSON, name)
        }
    }

    func testOracleCardOpensTheCallsChatBeforeAndAfterSaving() throws {
        let single = ChatSendReply(chatId: UUID(), shortId: "a", mode: "chat", response: "Answer", errors: nil).toMCPValue()
        let group = try makeReply(makeGroup(answers: [nil, "Second", "Third"])).toMCPValue()
        let export = OracleExportFile(path: path, instruction: AgentOracleExport.instruction(path: path, oracleLaneCount: 3))
        let short = ToolOutputFormatter.shortenedOracleGroup(value: group, export: export)
        let openContext = AgentOracleOpenContext(windowID: 1, workspaceID: UUID(), tabID: UUID())
        for (name, reply) in [("one Oracle", single), ("several Oracles", group), ("exported answers", short)] {
            let live = toolResult("ask_oracle", reply)
            let saved = try XCTUnwrap(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: live))
            let restored = AgentChatItem(kind: .toolResult, text: "", toolName: "ask_oracle", toolResultJSON: saved.resultJSON)
            for (state, card) in [("live", live), ("restored", restored)] {
                let userInfo = oracleToolResultPopoverUserInfo(item: card, openContext: openContext)
                XCTAssertEqual(userInfo?["chatID"] as? String, "a", "\(name), \(state)")
            }
        }
    }

    func testFollowUpStatusSurvivesSavingAndKeepsAnOuterFailure() throws {
        let partial = try makeReply(makeGroup())
        let failed = try makeReply(makeGroup(answers: [nil, "Answer"]))
        let plan = contextResult(partial, prompt: "Task", type: "plan")
        let review = contextResult(failed, prompt: "Task")
        let cases: [(AgentChatItem, AgentTranscriptToolStatus)] = [
            (toolResult("oracle_send", partial.toMCPValue()), .warning),
            (toolResult("context_builder", plan), .warning),
            (toolResult("context_builder", review), .failed),
            (toolResult("context_builder", .object(["rawOutput": plan, "status": .string("completed")])), .warning),
            (toolResult("context_builder", .object(["rawOutput": plan, "status": .string("failed")])), .failed)
        ]
        for (item, expected) in cases {
            XCTAssertEqual(AgentTranscriptToolNormalizer.status(for: item), expected)
            var execution = try XCTUnwrap(AgentTranscriptToolNormalizer.toolExecution(for: item))
            execution.status = .unknown
            let saved = try XCTUnwrap(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: item, toolExecution: execution))
            let restored = AgentChatItem(kind: .toolResult, text: "", toolName: item.toolName, toolResultJSON: saved.resultJSON)
            XCTAssertEqual(AgentTranscriptToolNormalizer.status(for: restored), expected)
        }
    }

    func testSuccessfulToolEnvelopeDoesNotHideAnOracleFailure() throws {
        let failed = try makeReply(makeGroup(answers: [nil, "Answer"]))
        let partial = try makeReply(makeGroup())
        let cases: [(String, Value, ToolCardStatus)] = [
            ("oracle_send", failed.toMCPValue(), .failure),
            ("ask_oracle", partial.toMCPValue(), .warning),
            ("context_builder", contextResult(failed, prompt: "Review"), .failure),
            ("context_builder", contextResult(partial, prompt: "Plan", type: "plan"), .warning)
        ]
        for (name, reply, expected) in cases {
            for wrapped in [false, true] {
                var payload: [String: Value] = try wrapped
                    ? ["status": .string("completed"), "rawOutput": reply]
                    : XCTUnwrap(reply.objectValue)
                payload["is_error"] = .bool(false)
                var item = toolResult(name, .object(payload))
                item.toolIsError = false
                XCTAssertEqual(AgentTranscriptToolNormalizer.status(for: item), expected == .failure ? .failed : .warning)
                XCTAssertEqual(ToolResultStatusResolver.resolve(toolIsError: false, raw: item.toolResultJSON, fallback: .neutral), expected)
                XCTAssertEqual(ToolResultStatusResolver.resolve(toolIsError: true, raw: item.toolResultJSON, fallback: .neutral), .failure)
            }
        }
    }

    func testCompletedACPCallKeepsPartialGroupStatusAndCounts() throws {
        let reply = try makeReply(makeGroup()).toMCPValue()
        let rawOutput = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply))
        let update = ACPToolUpdateResultAdapter.adaptedTerminalToolUpdatePayload(
            ["status": "completed", "rawOutput": rawOutput],
            sessionUpdate: "tool_call_update"
        )
        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(update["rawOutput"]))
        let item = try toolResult("ask_oracle", JSONDecoder().decode(Value.self, from: data))
        XCTAssertEqual(AgentTranscriptToolNormalizer.status(for: item), .warning)
        let saved = try XCTUnwrap(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: item))
        XCTAssertEqual(saved.transcriptStatus, .warning)
        let object = try JSONDecoder().decode(Value.self, from: Data(saved.resultJSON.utf8))
        XCTAssertEqual(object.objectValue?["oracle_count"], .int(3))
        XCTAssertEqual(object.objectValue?["oracle_completed_count"], .int(2))
        XCTAssertEqual(object.objectValue?["has_response"], .bool(true))
        XCTAssertEqual(AgentToolResultPersistencePolicy.persistedToolResultSummary(for: toolResult("ask_oracle", object))?.resultJSON, saved.resultJSON)
    }

    private func toolResult(_ name: String, _ value: Value) -> AgentChatItem {
        AgentChatItem(kind: .toolResult, text: "", toolName: name, toolResultJSON: ToolOutputFormatter.rawJSONString(value))
    }

    private func makeGroup(answers: [String?] = ["First answer", nil, "Last answer"], groupID: UUID = UUID()) throws -> OracleGroupResult {
        let results = try answers.enumerated().map { index, answer in
            let lane = OracleLane(laneIndex: index, chatID: ["a", "b", "c", "d", "e"][index], modelID: "model")
            if let answer {
                return try XCTUnwrap(OracleLaneResult(lane: lane, response: answer))
            }
            return OracleLaneResult(lane: lane, error: .init(code: .timeout, message: "Timed out.", partialResponse: "Unfinished"))
        }
        return try OracleGroupResult(groupID: groupID, oracleResults: results, warnings: [.init(code: "note", message: "Saved late.")])
    }

    private func makeReply(_ group: OracleGroupResult) -> ChatSendReply {
        ChatSendReply(chatId: UUID(), shortId: "a", mode: "review", response: "First answer", errors: nil, oracleGroup: group)
    }

    private func contextResult(_ reply: ChatSendReply, prompt: String, type: String = "review") -> Value {
        contextPayload(reply, prompt: prompt, type: type).toMCPValue()
    }

    private func contextPayload(_ reply: ChatSendReply, prompt: String, type: String, managed: Bool? = nil) -> ContextBuilderToolResult {
        ContextBuilderToolResult(
            tabID: "context", status: "completed", prompt: prompt, fileCount: 1, totalTokens: 100,
            userTotalTokens: nil, tokenNote: nil, tokenBudget: nil, promptMode: nil, agent: "codexExec", model: "gpt-5.6-sol-low",
            planningModel: nil, selection: "File.swift", responseType: type,
            plan: type == "review" ? nil : reply, review: type == "review" ? reply : nil,
            followUpHint: managed.map { ContextBuilderToolResult.continuationHint(for: reply, mode: type, managed: $0) } ?? "Continue here."
        )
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
