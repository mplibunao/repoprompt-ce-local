import Foundation
import os
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import SwiftOpenAI
import XCTest

@MainActor
final class OracleTransportActivityPropagationTests: XCTestCase {
    func testOpenAIDecodedChunkAdapterPreservesChoiceAndDeltaSemantics() throws {
        func chunk(_ object: [String: Any]) throws -> ChatCompletionChunkObject {
            let data = try JSONSerialization.data(withJSONObject: object)
            return try JSONDecoder().decode(ChatCompletionChunkObject.self, from: data)
        }

        let heartbeatChoice: [String: Any] = ["delta": [String: Any](), "index": 0]
        let semanticChoice: [String: Any] = ["delta": ["content": "content"], "index": 1]

        XCTAssertTrue(try OpenAIProvider.isTransportActivityChunk(chunk(["choices": [heartbeatChoice]])))
        XCTAssertTrue(try OpenAIProvider.isTransportActivityChunk(chunk([
            "choices": [heartbeatChoice, semanticChoice]
        ])))
        XCTAssertFalse(try OpenAIProvider.isTransportActivityChunk(chunk(["choices": []])))
        XCTAssertFalse(try OpenAIProvider.isTransportActivityChunk(chunk([
            "choices": [["index": 0]]
        ])))

        let semanticDeltas: [[String: Any]] = [
            ["content": "content"],
            ["reasoning_content": "reasoning"],
            ["role": "assistant"],
            ["tool_calls": [[
                "index": 0,
                "id": "call-1",
                "type": "function",
                "function": ["arguments": "{}", "name": "tool"]
            ]]],
            ["function_call": ["arguments": "{}", "name": "tool"]],
            ["refusal": "refusal"]
        ]
        for delta in semanticDeltas {
            XCTAssertFalse(try OpenAIProvider.isTransportActivityChunk(chunk([
                "choices": [["delta": delta, "index": 0]]
            ])))
        }

        XCTAssertFalse(try OpenAIProvider.isTransportActivityChunk(chunk([
            "choices": [["delta": [String: Any](), "finish_reason": "stop", "index": 0]]
        ])))
        XCTAssertFalse(try OpenAIProvider.isTransportActivityChunk(chunk([
            "choices": [heartbeatChoice],
            "usage": ["prompt_tokens": 1, "completion_tokens": 2, "total_tokens": 3]
        ])))
    }

    func testOpenAITransportPredicateRejectsEachSemanticFact() {
        func classifies(
            hasChoice: Bool = true,
            hasDelta: Bool = true,
            content: String? = nil,
            reasoning: String? = nil,
            role: String? = nil,
            hasToolCalls: Bool = false,
            hasFunctionCall: Bool = false,
            refusal: String? = nil,
            hasFinishReason: Bool = false,
            hasUsage: Bool = false
        ) -> Bool {
            OpenAIProvider.isTransportActivityChunk(
                hasChoice: hasChoice,
                hasDelta: hasDelta,
                content: content,
                reasoning: reasoning,
                role: role,
                hasToolCalls: hasToolCalls,
                hasFunctionCall: hasFunctionCall,
                refusal: refusal,
                hasFinishReason: hasFinishReason,
                hasUsage: hasUsage
            )
        }

        XCTAssertTrue(classifies())
        XCTAssertFalse(classifies(hasChoice: false))
        XCTAssertFalse(classifies(hasDelta: false))
        XCTAssertFalse(classifies(content: "content"))
        XCTAssertFalse(classifies(reasoning: "reasoning"))
        XCTAssertFalse(classifies(role: "assistant"))
        XCTAssertFalse(classifies(hasToolCalls: true))
        XCTAssertFalse(classifies(hasFunctionCall: true))
        XCTAssertFalse(classifies(refusal: "refusal"))
        XCTAssertFalse(classifies(hasFinishReason: true))
        XCTAssertFalse(classifies(hasUsage: true))
    }

    func testAIQueriesServiceSanitizesTransportAndStatusActivityOutput() throws {
        let activities = [
            (
                label: "canonical transport",
                result: AIStreamResult(
                    type: AIStreamResult.transportActivityType,
                    text: "ignored",
                    reasoning: "ignored",
                    promptTokens: 1,
                    completionTokens: 2,
                    cost: 3,
                    providerSessionID: "ignored",
                    cleanupHandle: ProviderConversationCleanupHandle(
                        provider: "ignored",
                        conversationID: "ignored"
                    )
                )
            ),
            (
                label: "Codex reconnect",
                result: AIStreamResult(
                    type: "status",
                    text: "Reconnecting... 2/5 <retry>",
                    reasoning: "must not leak",
                    promptTokens: 4,
                    completionTokens: 5,
                    cost: 6,
                    providerSessionID: "ignored",
                    cleanupHandle: ProviderConversationCleanupHandle(
                        provider: "ignored",
                        conversationID: "ignored"
                    )
                )
            ),
            (
                label: "ACP session title",
                result: AIStreamResult(type: "status", text: "Updated session title")
            ),
            (
                label: "Claude-compatible status",
                result: AIStreamResult(type: "status", text: "Retrying request")
            )
        ]

        for activity in activities {
            let output = try XCTUnwrap(
                AIQueriesService.transportActivityOutput(for: activity.result),
                activity.label
            )
            XCTAssertEqual(output.text, "", activity.label)
            XCTAssertNil(output.reasoning, activity.label)
            XCTAssertEqual(output.tokens, ChatTokenInfo(), activity.label)
            XCTAssertNil(output.terminalOutcome, activity.label)
            XCTAssertNil(output.cleanupHandle, activity.label)
            XCTAssertTrue(output.isTransportActivity, activity.label)
        }

        XCTAssertNil(
            AIQueriesService.transportActivityOutput(
                for: AIStreamResult(type: "content", text: "reconnecting is semantic here")
            )
        )
    }

    func testOracleStatusOnlyStreamRecordsActivityWithoutSemanticStateOrPersistence() async throws {
        let fixture = try await makeOracleStreamingFixture(name: "status-only")
        addTeardownBlock { await fixture.cleanup() }
        let activityObserved = expectation(description: "status activity observed")
        let progress = OracleProgressRecorder()

        let startedQueryID = await fixture.oracle.sendMessage(
            "prompt",
            sessionID: fixture.sessionID,
            overrideModel: fixture.model,
            overrideMode: .chat,
            selectionOverride: StoredSelection(),
            overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "prompt"),
            completionPolicy: .contextBuilderStrict,
            onProgress: { text, _ in progress.record(text) }
        )
        let queryID = try XCTUnwrap(startedQueryID)
        let observerID = fixture.oracle.addMessageLifecycleActivityObserver(for: queryID) { event in
            if event.kind == .streamActivity {
                activityObserved.fulfill()
            }
        }
        defer {
            fixture.oracle.removeMessageLifecycleActivityObserver(for: queryID, observerID: observerID)
        }

        await fixture.stream.waitUntilReady()
        try await fixture.stream.yield(XCTUnwrap(AIQueriesService.transportActivityOutput(
            for: AIStreamResult(type: "status", text: "Reconnecting... 1/5")
        )))
        await fulfillment(of: [activityObserved], timeout: 1)

        XCTAssertNotNil(fixture.oracle.lastObservedStreamActivityForTesting(for: queryID))
        XCTAssertFalse(fixture.oracle.hasSeenNonReasoningTextForTesting(for: queryID))
        XCTAssertFalse(fixture.oracle.hasStreamInactivityWatchdogForTesting(for: queryID))
        XCTAssertEqual(fixture.oracle.getChatMessage(withId: queryID)?.content, "")
        XCTAssertTrue(progress.values.isEmpty)

        await fixture.stream.yield(ChatStreamOutput(
            text: "",
            reasoning: nil,
            tokens: ChatTokenInfo(),
            terminalOutcome: .completed
        ))
        await fixture.stream.finish()

        do {
            _ = try await fixture.oracle.waitForContextBuilderCompletion(queryID)
            XCTFail("Expected transport-only completion to contain no answer")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .emptyProcessedContent)
        }

        let reloaded = try await fixture.reloadPersistedSession()
        XCTAssertFalse(reloaded.messages.contains { !$0.isUser && $0.rawText.contains("Reconnecting") })
    }

    func testOracleStatusAroundContentPreservesExactSemanticAnswerAndPersistence() async throws {
        let fixture = try await makeOracleStreamingFixture(name: "status-content")
        addTeardownBlock { await fixture.cleanup() }
        let firstContentObserved = expectation(description: "first semantic content observed")
        let firstChunk = "Line one\n\n  Indented café 🧪\n"
        let secondChunk = "Line three reconnecting"
        let expected = firstChunk + secondChunk
        let progress = OracleProgressRecorder()

        let startedQueryID = await fixture.oracle.sendMessage(
            "prompt",
            sessionID: fixture.sessionID,
            overrideModel: fixture.model,
            overrideMode: .chat,
            selectionOverride: StoredSelection(),
            overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "prompt"),
            completionPolicy: .contextBuilderStrict,
            onProgress: { text, _ in
                progress.record(text)
                if text == firstChunk {
                    firstContentObserved.fulfill()
                }
            }
        )
        let queryID = try XCTUnwrap(startedQueryID)

        await fixture.stream.waitUntilReady()
        try await fixture.stream.yield(XCTUnwrap(AIQueriesService.transportActivityOutput(
            for: AIStreamResult(type: "status", text: "Reconnecting... 1/5")
        )))
        XCTAssertFalse(fixture.oracle.hasSeenNonReasoningTextForTesting(for: queryID))

        await fixture.stream.yield(ChatStreamOutput(
            text: firstChunk,
            reasoning: nil,
            tokens: ChatTokenInfo()
        ))
        await fulfillment(of: [firstContentObserved], timeout: 1)
        XCTAssertTrue(fixture.oracle.hasSeenNonReasoningTextForTesting(for: queryID))

        try await fixture.stream.yield(XCTUnwrap(AIQueriesService.transportActivityOutput(
            for: AIStreamResult(type: "status", text: "Retrying request")
        )))
        await fixture.stream.yield(ChatStreamOutput(
            text: secondChunk,
            reasoning: nil,
            tokens: ChatTokenInfo(),
            terminalOutcome: .completed
        ))
        await fixture.stream.finish()

        let response = try await fixture.oracle.waitForContextBuilderCompletion(queryID)
        XCTAssertEqual(response, expected)
        XCTAssertEqual(progress.values.last, expected)
        XCTAssertTrue(progress.values.allSatisfy { !$0.contains("Retrying request") })
        XCTAssertFalse(fixture.oracle.hasStreamInactivityWatchdogForTesting(for: queryID))

        let reloaded = try await fixture.reloadPersistedSession()
        XCTAssertEqual(reloaded.messages.first(where: { !$0.isUser })?.rawText, expected)
    }

    func testClaudeThinkingReachesTheChatOnceAndBeforeTheAnswer() async throws {
        let turn = try await startScriptedClaudeTurn(name: "claude-thinking")
        let thought = "Weighing both options."
        let lines = try [
            claudeBlockStart("thinking", parent: "tool"),
            claudeDelta("thinking", "A subagent's thought.", parent: "tool"),
            claudeBlockStart("thinking"),
            claudeDelta("thinking", "Weighing "),
            claudeDelta("thinking", ""),
            claudeDelta("thinking", "both options."),
            claudeAssistantLine([["type": "thinking", "thinking": thought]]),
            claudeBlockStart("text"),
            claudeDelta("text", "The answer."),
            claudeAssistantLine([["type": "text", "text": "The answer."]]),
            #"{"type":"result","subtype":"success","is_error":false,"result":"The answer."}"#
        ].map { Data(($0 + "\n").utf8) }

        // Each part ends inside a line, as a chunk of the CLI's output can.
        try turn.play(1, Data(lines[..<3].joined()) + lines[3].prefix(40))
        let begun = try await turn.message { $0.hasStartedReasoning }
        XCTAssertTrue(begun.hasStartedReasoning, "the start of the thinking didn't reach the chat")
        XCTAssertEqual(begun.reasoningContent, "")

        try turn.play(2, lines[3].dropFirst(40) + Data(lines[4 ..< 7].joined()) + lines[7].prefix(40))
        let thinking = try await turn.message { $0.reasoningContent == thought }
        XCTAssertEqual(thinking.reasoningContent, thought)
        XCTAssertEqual(thinking.content, "", "the answer came before the thinking")

        try turn.play(3, lines[7].dropFirst(40) + Data(lines[8...].joined()))
        let answered = try await turn.message { $0.isFinalized }
        XCTAssertEqual(answered.content, "The answer.")
        XCTAssertEqual(answered.reasoningContent, thought, "the finished block repeated the thinking")
    }

    func testClaudeThinkingOnlyInTheFinishedBlockReachesTheChatBeforeTheAnswer() async throws {
        let turn = try await startScriptedClaudeTurn(name: "claude-finished-thinking")
        let thought = "Weighing both options."
        let thinkingLines = try [
            claudeBlockStart("thinking"),
            claudeDelta("thinking", ""),
            claudeAssistantLine([["type": "thinking", "thinking": thought]])
        ]
        try turn.play(1, Data(thinkingLines.map { $0 + "\n" }.joined().utf8))
        let thinking = try await turn.message { $0.reasoningContent == thought }
        XCTAssertEqual(thinking.reasoningContent, thought)
        XCTAssertEqual(thinking.content, "")

        try turn.play(2, Data((claudeAssistantLine([["type": "text", "text": "The answer."]]) + "\n").utf8))
        try turn.play(3, Data(#"{"type":"result","subtype":"success","is_error":false,"result":"The answer."}"#.utf8))
        let answered = try await turn.message { $0.isFinalized }
        XCTAssertEqual(answered.content, "The answer.")
        XCTAssertEqual(answered.reasoningContent, thought)
    }

    private func claudeBlockStart(_ type: String, parent: Any = NSNull()) throws -> String {
        try claudeEventLine([
            "type": "stream_event", "parent_tool_use_id": parent,
            "event": ["type": "content_block_start", "index": 0, "content_block": ["type": type, type: ""]]
        ])
    }

    private func claudeDelta(_ type: String, _ text: String, parent: Any = NSNull()) throws -> String {
        try claudeEventLine([
            "type": "stream_event", "parent_tool_use_id": parent,
            "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "\(type)_delta", type: text]]
        ])
    }

    /// Asks a Claude Code Oracle whose `claude` is a script. The script prints the parts 1, 2 and 3 of a
    /// made-up stream, each when its file appears, so that the chat can be checked between them.
    private func startScriptedClaudeTurn(name: String) async throws -> ScriptedClaudeTurn {
        let fixture = try await makeOracleStreamingFixture(name: name)
        addTeardownBlock { await fixture.cleanup() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleTransportActivityPropagationTests-claude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let script = "for part in 1 2 3; do until [ -e $part ]; do /bin/sleep 0.02; done; /bin/cat $part; done"
        let provider = ClaudeCodeProvider(
            defaultRequestTimeout: 60,
            maxRetries: 0,
            runner: CLIProcessRunner(config: CLIProcessConfiguration(
                command: "/bin/sh",
                workingDirectory: root.path,
                additionalPaths: [],
                commandSuffix: ["-c", script, "sh"],
                shellLookupMode: .disabled
            )),
            configService: MCPConfigExportService(
                identity: .repoPromptCE(.debug),
                configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true)
            )
        )
        addTeardownBlock { await provider.dispose() }
        let queries = AIQueriesService(
            keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
            createProviderOverride: { _ in provider }
        )
        fixture.oracle.setOraclePostPackagingTransportOverrideForTesting { message, _ in
            try await queries.sendPrompt(message, model: .claudeCode)
        }
        let queryID = await fixture.oracle.sendMessage(
            "prompt",
            sessionID: fixture.sessionID,
            overrideModel: fixture.model,
            overrideMode: .chat,
            selectionOverride: StoredSelection(),
            overrideAIMessage: AIMessage(systemPrompt: "system", userMessage: "prompt")
        )
        return try ScriptedClaudeTurn(oracle: fixture.oracle, queryID: XCTUnwrap(queryID), folder: root)
    }

    func testOraclePostContentWatchdogUsesStrictGraceBoundary() {
        let grace = OracleViewModel.postContentGrace
        let epsilon = 0.001
        let origin = Date(timeIntervalSinceReferenceDate: 0)

        for cycle in 1 ... 3 {
            let heartbeat = origin.addingTimeInterval(Double(cycle) * (grace - epsilon))
            let scheduledCheck = origin.addingTimeInterval(Double(cycle) * grace)
            XCTAssertFalse(
                OracleViewModel.shouldFireStreamInactivityWatchdog(
                    lastActivityAt: heartbeat,
                    now: scheduledCheck,
                    grace: grace
                )
            )
        }

        XCTAssertFalse(
            OracleViewModel.shouldFireStreamInactivityWatchdog(
                lastActivityAt: origin,
                now: origin.addingTimeInterval(grace),
                grace: grace
            )
        )
        XCTAssertTrue(
            OracleViewModel.shouldFireStreamInactivityWatchdog(
                lastActivityAt: origin,
                now: origin.addingTimeInterval(grace + epsilon),
                grace: grace
            )
        )
    }

    @MainActor
    func testOracleCoalescesTransportProgressWhileTrackingEveryHeartbeat() {
        let oracle = makeOracleViewModel()
        let recorder = OracleLifecycleActivityRecorder()
        let queryID = UUID()
        let observerID = oracle.addMessageLifecycleActivityObserver(for: queryID) {
            recorder.record($0)
        }
        defer {
            oracle.removeMessageLifecycleActivityObserver(
                for: queryID,
                observerID: observerID
            )
        }

        let origin = Date(timeIntervalSinceReferenceDate: 100)
        var latestActivity = origin
        for step in 0 ... 9 {
            latestActivity = origin.addingTimeInterval(Double(step) / 10.0)
            oracle.recordObservedStreamActivity(
                for: queryID,
                at: latestActivity
            )
        }

        XCTAssertEqual(recorder.kinds, [.streamActivity])
        XCTAssertEqual(
            oracle.lastObservedStreamActivityForTesting(for: queryID),
            latestActivity
        )

        oracle.recordObservedStreamActivity(
            for: queryID,
            at: origin.addingTimeInterval(1.0)
        )
        XCTAssertEqual(recorder.kinds, [.streamActivity, .streamActivity])
    }

    @MainActor
    func testOracleMapsTransportAndSemanticOutputsToExistingStreamActivity() {
        let transportOutput = ChatStreamOutput(
            text: "",
            reasoning: nil,
            tokens: ChatTokenInfo(),
            isTransportActivity: true
        )
        let emptyOutput = ChatStreamOutput(
            text: "",
            reasoning: nil,
            tokens: ChatTokenInfo()
        )
        let contentOutput = ChatStreamOutput(
            text: "hello",
            reasoning: nil,
            tokens: ChatTokenInfo()
        )
        let reasoningOutput = ChatStreamOutput(
            text: "",
            reasoning: "thinking",
            tokens: ChatTokenInfo()
        )

        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: transportOutput), .streamActivity)
        XCTAssertNil(OracleViewModel.lifecycleActivityKind(for: emptyOutput))
        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: contentOutput), .streamActivity)
        XCTAssertEqual(OracleViewModel.lifecycleActivityKind(for: reasoningOutput), .streamActivity)
    }

    func testQuitWaitsForTheProviderToEndButNotPastItsLimit() async throws {
        let provider = SlowlyEndingProvider()
        let oracle = makeOracleViewModel { _ in provider }
        let service = oracle.aiQueriesService
        let message = AIMessage(systemPrompt: "", userMessage: "Question")
        let (_, stream) = try await service.sendPrompt(message, model: .gpt5)
        var answer = stream.makeAsyncIterator()
        _ = try await answer.next()

        await oracle.stopAnswersForTermination(limit: .milliseconds(100))
        await provider.disposal.waitUntilEntered()
        let runsOn = await service.hasLiveStreams
        XCTAssertTrue(runsOn)
        do {
            _ = try await service.sendPrompt(message, model: .gpt5)
            XCTFail("A quit started another provider")
        } catch is CancellationError {}

        let ending = Task {
            try? await Task.sleep(for: .milliseconds(100))
            await provider.disposal.open()
        }
        await oracle.stopAnswersForTermination(limit: .seconds(30))
        let isLeft = await service.hasLiveStreams
        XCTAssertFalse(isLeft)
        await ending.value
    }

    func testSendPromptPassesProjectAccessOnlyToFullAgentOracles() async throws {
        let access = try XCTUnwrap(OracleProjectAccess.make(
            mappings: [DomainMutationPhysicalRootMapping(canonicalRoot: "/work/main", physicalRoot: "/work/wt")],
            contentRecords: []
        ))
        let message = AIMessage(
            systemPrompt: "",
            conversationMessages: [ConversationEntry(role: .user, content: "Question")],
            temperature: nil,
            promptSectionsOrder: PromptAssemblyBuilder.defaultSectionOrder,
            disabledPromptSections: [],
            projectAccess: access
        )
        let cases: [(model: AIModel, expected: OracleProjectAccess?)] = [
            (.antigravityCustom(name: "gemini-4-neon-high"), access),
            (.gpt5, nil)
        ]
        for (model, expected) in cases {
            let received = OSAllocatedUnfairLock(initialState: [OracleProjectAccess?]())
            let service = makeQueriesService(ScriptedProvider { message in
                received.withLock { $0.append(message.projectAccess) }
                return AsyncThrowingStream {
                    $0.yield(AIStreamResult(type: "message_stop", text: nil))
                    $0.finish()
                }
            })

            for try await _ in try await service.sendPrompt(message, model: model).stream {}

            XCTAssertEqual(received.withLock { $0 }, [expected], model.rawValue)
        }
    }

    func testAntigravityProgressReachesTheCallerBeforeTheAnswer() async throws {
        let (results, agent) = AsyncThrowingStream.makeStream(of: AIStreamResult.self)
        defer { agent.finish() }
        let service = makeQueriesService(ScriptedProvider { _ in results })
        let note = "Reading the tests."
        agent.yield(AIStreamResult(type: "reasoning", text: nil, reasoning: note))
        let (_, stream) = try await service.sendPrompt(
            AIMessage(systemPrompt: "", userMessage: "Question"),
            model: .antigravityCustom(name: "gemini-4-neon-high")
        )
        let noteArrived = expectation(description: "the note arrived while the answer was held back")
        let reader = Task {
            var outputs: [ChatStreamOutput] = []
            for try await output in stream {
                outputs.append(output)
                if outputs.count == 1 {
                    noteArrived.fulfill()
                }
            }
            return outputs
        }
        await fulfillment(of: [noteArrived], timeout: 10)

        agent.yield(AIStreamResult(type: "content", text: "The answer."))
        agent.yield(AIStreamResult(type: "message_stop", text: nil))
        agent.finish()

        let outputs = try await reader.value
        XCTAssertEqual(outputs.first?.text, "")
        XCTAssertNil(outputs.first?.terminalOutcome)
        XCTAssertEqual(outputs.compactMap(\.reasoning).filter { !$0.isEmpty }, [note])
        XCTAssertEqual(outputs.map(\.text).joined(), "The answer.")
        XCTAssertEqual(outputs.last?.terminalOutcome, .completed)
    }

    private func makeQueriesService(_ provider: ScriptedProvider) -> AIQueriesService {
        AIQueriesService(
            keyManager: KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())),
            createProviderOverride: { _ in provider }
        )
    }

    // MARK: - Claude stream-json completion

    func testClaudeStreamJSONPreservesOrderedTopLevelText() throws {
        let firstBlock = String(repeating: "First section. ", count: 2000) + "\n```swift\nfunc handl"
        let textDelta: [String: Any] = [
            "type": "stream_event",
            "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "First section. "]]
        ]
        let terminal: [String: Any] = [
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "result": "Done.",
            "usage": ["input_tokens": 11, "output_tokens": 7],
            "total_cost_usd": 0.12
        ]
        let output = try [
            "[SandboxDebug] Preparing sandbox",
            claudeEventLine(["type": "system", "subtype": "init"]),
            claudeEventLine(textDelta),
            claudeAssistantLine([
                ["type": "thinking", "thinking": "private reasoning"],
                ["type": "text", "text": firstBlock],
                ["type": "tool_use", "id": "tool_1", "text": "not answer text"]
            ], stopReason: "max_tokens"),
            claudeEventLine(["type": "user", "message": ["role": "user", "content": "continue"]]),
            claudeAssistantLine([["type": "text", "text": "subagent text"]], parentToolUseID: "child"),
            "[SandboxDebug] Sandbox ready",
            claudeEventLine(textDelta),
            claudeAssistantLine([
                ["type": "text", "text": "eRequest() {}\n"],
                ["type": "text", "text": "```\n\n"]
            ]),
            claudeAssistantLine([["type": "text", "text": "  Done.  "]]),
            claudeEventLine(terminal)
        ].joined(separator: "\n")

        let completion = try ClaudeCodeProvider.parseStreamJSONCompletionPayload(Data(output.utf8))

        XCTAssertEqual(completion.text, firstBlock + "eRequest() {}\n" + "```\n\n" + "  Done.  ")
        XCTAssertEqual(completion.promptTokens, 11)
        XCTAssertEqual(completion.completionTokens, 7)
        XCTAssertEqual(try XCTUnwrap(completion.cost), 0.12, accuracy: 1e-9)
    }

    func testClaudeStreamJSONFallsBackToTerminalResultWithoutAnswerText() throws {
        let terminal: [String: Any] = [
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "result": "Done",
            "usage": ["input_tokens": 3, "output_tokens": 2]
        ]
        let output = try [
            claudeEventLine(["type": "system", "subtype": "init"]),
            claudeAssistantLine([["type": "thinking", "thinking": "only thinking"]]),
            claudeAssistantLine([["type": "text", "text": "subagent text"]], parentToolUseID: "child"),
            claudeEventLine(terminal)
        ].joined(separator: "\n")

        let completion = try ClaudeCodeProvider.parseStreamJSONCompletionPayload(Data(output.utf8))

        XCTAssertEqual(completion.text, "Done")
        XCTAssertEqual(completion.promptTokens, 3)
        XCTAssertEqual(completion.completionTokens, 2)
    }

    func testClaudeStreamJSONDropsReplacedAndRetractedMessages() throws {
        let intro = try claudeAssistantLine([["type": "text", "text": "Intro. "]], uuid: "intro")
        let refused = try claudeAssistantLine([["type": "text", "text": "Partial ans"]], uuid: "refused")
        let answer: [[String: Any]] = [["type": "text", "text": "Full answer"]]
        let retraction = try claudeEventLine([
            "type": "system",
            "subtype": "model_refusal_fallback",
            "retracted_message_uuids": ["refused", "unknown"]
        ])
        let terminal = #"{"type":"result","subtype":"success","is_error":false,"result":"Full answer"}"#
        let cases: [(label: String, lines: [String])] = try [
            (
                "a later message names the one it replaces",
                [intro, refused, claudeAssistantLine(answer, uuid: "answer", supersedes: ["refused-thinking", "refused"])]
            ),
            (
                "the replacing message has no text of its own",
                [
                    intro,
                    refused,
                    claudeAssistantLine(
                        [["type": "thinking", "thinking": "again"]],
                        uuid: "thinking",
                        supersedes: ["refused"]
                    ),
                    claudeAssistantLine(answer, uuid: "answer")
                ]
            ),
            (
                "a system notice retracts it after the answer",
                [intro, refused, claudeAssistantLine(answer, uuid: "answer"), retraction]
            )
        ]

        for row in cases {
            let output = (row.lines + [terminal]).joined(separator: "\n")
            let completion = try ClaudeCodeProvider.parseStreamJSONCompletionPayload(Data(output.utf8))
            XCTAssertEqual(completion.text, "Intro. Full answer", row.label)
        }
    }

    func testClaudeStreamJSONRejectsMalformedOrMissingTerminal() throws {
        let assistant = try claudeAssistantLine([["type": "text", "text": "PRIVATE ANSWER TEXT"]])
        let success = #"{"type":"result","subtype":"success","is_error":false,"result":"Done"}"#
        let truncatedAssistant = #"{"type":"assistant","message":{"content":[{"type":"text","text":"PRIVATE ANSWER TEXT"#
        let truncatedDelta = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"#
        let cases: [(label: String, output: String, detail: String)] = [
            (
                "missing terminal",
                assistant,
                "Claude CLI returned stream JSON without completion payload"
            ),
            (
                "diagnostics only",
                "[SandboxDebug] no events",
                "Claude CLI returned no stream JSON events"
            ),
            (
                "malformed middle line",
                [assistant, truncatedAssistant, success].joined(separator: "\n"),
                "Claude CLI returned malformed stream JSON (line 2)"
            ),
            (
                "malformed stream_event line",
                [assistant, truncatedDelta, success].joined(separator: "\n"),
                "Claude CLI returned malformed stream JSON (line 2)"
            ),
            (
                "truncated line after the terminal",
                [assistant, success, "{"].joined(separator: "\n"),
                "Claude CLI returned malformed stream JSON (line 3)"
            )
        ]

        for row in cases {
            XCTAssertEqual(claudeStreamJSONFailureDetail(row.output), row.detail, row.label)
        }
    }

    func testClaudeStreamJSONRejectsTerminalErrors() throws {
        let assistant = try claudeAssistantLine([["type": "text", "text": "Partial answer"]])
        let cases: [(label: String, terminal: String, detail: String)] = [
            (
                "error event",
                #"{"type":"error","message":"Event failed"}"#,
                "Event failed"
            ),
            (
                "error event type in another case",
                #"{"type":"Error","message":"Mixed case"}"#,
                "Mixed case"
            ),
            (
                "is_error result",
                #"{"type":"result","subtype":"success","is_error":true,"result":"API Error: overloaded"}"#,
                "API Error: overloaded"
            ),
            (
                "error subtype",
                #"{"type":"result","subtype":"error_max_turns","result":"Reached max turns"}"#,
                "Reached max turns"
            ),
            (
                "error subtype in another case",
                #"{"type":"result","subtype":"ERROR_DURING_EXECUTION","result":"Aborted"}"#,
                "Aborted"
            ),
            (
                "non-empty errors array",
                #"{"type":"result","subtype":"success","is_error":false,"errors":["First failure","Second"]}"#,
                "First failure"
            ),
            (
                "error without usable text",
                #"{"type":"result","is_error":true}"#,
                "Claude CLI returned an error"
            )
        ]

        for row in cases {
            XCTAssertEqual(
                claudeStreamJSONFailureDetail([assistant, row.terminal].joined(separator: "\n")),
                row.detail,
                row.label
            )
        }
    }

    func testClaudeStreamJSONExtractsTerminalFailureDetail() throws {
        let assistant = try claudeAssistantLine([["type": "text", "text": "Partial answer"]])
        let abortedTerminal = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Request was aborted by user"],"usage":{"input_tokens":11,"output_tokens":0}}"#
        let cases: [(label: String, stdout: String, detail: String?)] = [
            (
                "structured terminal error after answer text",
                [assistant, abortedTerminal].joined(separator: "\n"),
                "Request was aborted by user"
            ),
            (
                "error entry object",
                #"{"type":"result","is_error":true,"errors":[{"message":"Nested failure"}]}"#,
                "Nested failure"
            ),
            (
                "error event text is trimmed",
                #"{"type":"error","error":"  Upstream failed  "}"#,
                "Upstream failed"
            ),
            (
                "launch diagnostics before any JSON",
                "[SandboxDebug] starting\nError: unknown option '--include-partial-messages'\n\n",
                "Error: unknown option '--include-partial-messages'"
            ),
            (
                "events without a terminal, then a crash line",
                [assistant, "Segmentation fault: 11"].joined(separator: "\n"),
                "Segmentation fault: 11"
            ),
            (
                "truncated line before a structured error",
                ["{", abortedTerminal].joined(separator: "\n"),
                "Request was aborted by user"
            ),
            (
                "truncated line after a structured error",
                [abortedTerminal, "{"].joined(separator: "\n"),
                "Request was aborted by user"
            ),
            (
                "successful terminal from a failing process",
                [assistant, #"{"type":"result","subtype":"success","result":"Done"}"#].joined(separator: "\n"),
                nil
            ),
            (
                "error terminal without usable text",
                #"{"type":"result","is_error":true}"#,
                nil
            ),
            (
                "events without a terminal or a plain line",
                assistant,
                nil
            )
        ]

        for row in cases {
            XCTAssertEqual(
                ClaudeCodeProvider.extractStreamJSONErrorDetail(from: Data(row.stdout.utf8)),
                row.detail,
                row.label
            )
        }
    }

    private func claudeEventLine(_ event: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func claudeAssistantLine(
        _ blocks: [[String: Any]],
        parentToolUseID: Any = NSNull(),
        stopReason: String = "end_turn",
        uuid: String? = nil,
        supersedes: [String]? = nil
    ) throws -> String {
        var event: [String: Any] = [
            "type": "assistant",
            "parent_tool_use_id": parentToolUseID,
            "message": ["id": "msg_1", "stop_reason": stopReason, "content": blocks]
        ]
        event["uuid"] = uuid
        event["supersedes"] = supersedes
        return try claudeEventLine(event)
    }

    /// The `invalidResponse` detail the codec throws for `output`, or nil when it parses.
    private func claudeStreamJSONFailureDetail(_ output: String) -> String? {
        do {
            _ = try ClaudeCodeProvider.parseStreamJSONCompletionPayload(Data(output.utf8))
            return nil
        } catch let AIProviderError.invalidResponse(detail) {
            return detail
        } catch {
            return "unexpected error: \(error)"
        }
    }

    @MainActor
    private func makeOracleViewModel(createProvider: AIQueriesService.CreateProviderOverride? = nil) -> OracleViewModel {
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let aiQueriesService = AIQueriesService(keyManager: keyManager, createProviderOverride: createProvider)
        let fileManager = WorkspaceFilesViewModel()
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -696,
            settingsManager: WindowSettingsManager(windowID: -696)
        )
        let workspaceManager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        return OracleViewModel(
            aiQueriesService: aiQueriesService,
            promptViewModel: prompt,
            workspaceManager: workspaceManager,
            chatData: ChatDataService()
        )
    }
}

/// Answers each message with the stream that the test makes for it.
private struct ScriptedProvider: AIProvider {
    let respond: @Sendable (AIMessage) -> AsyncThrowingStream<AIStreamResult, Error>

    func streamMessage(_ message: AIMessage, model _: AIModel, maxTokens _: Int?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        respond(message)
    }

    func completeMessage(_: AIMessage, model _: AIModel, maxTokens _: Int?) async throws -> AICompletionResult {
        throw CancellationError()
    }

    func dispose() async {}
}

/// Answers until it's stopped, and then holds its disposal, as a provider does while its process ends.
private struct SlowlyEndingProvider: AIProvider {
    let disposal = ContextBuilderTestGate()

    func streamMessage(_: AIMessage, model _: AIModel, maxTokens _: Int?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        AsyncThrowingStream { $0.yield(AIStreamResult(type: "status", text: nil)) }
    }

    func completeMessage(_: AIMessage, model _: AIModel, maxTokens _: Int?) async throws -> AICompletionResult {
        throw CancellationError()
    }

    func dispose() async {
        await disposal.wait()
    }
}

@MainActor
private struct ScriptedClaudeTurn {
    let oracle: OracleViewModel
    let queryID: UUID
    let folder: URL

    func play(_ part: Int, _ output: Data) throws {
        try output.write(to: folder.appendingPathComponent("\(part)"), options: .atomic)
    }

    /// The answer once `condition` holds, or as it is after 30 seconds.
    func message(once condition: @MainActor (AIChatMessage) -> Bool) async throws -> AIChatMessage {
        _ = await MCPWindowTestSupport.waitUntil(timeout: .seconds(30)) {
            oracle.getChatMessage(withId: queryID).map(condition) == true
        }
        return try XCTUnwrap(oracle.getChatMessage(withId: queryID))
    }
}

@MainActor
private struct OracleStreamingFixture {
    let window: WindowState
    let storageRoot: URL
    let repositoryRoot: URL
    let workspaceID: UUID
    let sessionID: UUID
    let model: AIModel
    let stream: OracleControlledStream

    var oracle: OracleViewModel {
        window.oracleViewModel
    }

    func reloadPersistedSession() async throws -> ChatSession {
        oracle.autosaveChatHistory(for: sessionID, force: true)
        await oracle.drainTrackedAutosaves(for: workspaceID)
        let fileURL = try XCTUnwrap(oracle.sessions.first(where: { $0.id == sessionID })?.fileURL)
        return try await ChatDataService().loadChatSession(from: fileURL)
    }

    func cleanup() async {
        oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
        window.beginClose()
        await window.workspaceFilesViewModel.stopFileWatchers()
        WindowStatesManager.shared.unregisterWindowState(window)
        await ChatDataService.test_setWorkspaceRootOverride(nil)
        try? FileManager.default.removeItem(at: repositoryRoot)
        try? FileManager.default.removeItem(at: storageRoot)
    }
}

@MainActor
private func makeOracleStreamingFixture(name: String) async throws -> OracleStreamingFixture {
    let storageRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("OracleTransportActivityPropagationTests-storage-\(name)-\(UUID().uuidString)")
    let repositoryRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("OracleTransportActivityPropagationTests-repo-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repositoryRoot, withIntermediateDirectories: true)
    await ChatDataService.test_setWorkspaceRootOverride(storageRoot)

    let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
    GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
    let window = WindowState()
    GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
    WindowStatesManager.shared.registerWindowState(window)
    await window.workspaceManager.awaitInitialized()

    let workspace = window.workspaceManager.createWorkspace(
        name: name,
        repoPaths: [repositoryRoot.path],
        ephemeral: true
    )
    await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: name)
    let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.id)
    let createdTab = await window.promptManager.createBackgroundComposeTab(
        strategy: .blank,
        name: "Oracle transport"
    )
    let tab = try XCTUnwrap(createdTab)
    await window.promptManager.switchComposeTab(tab.id)

    let model = AIModel.openaiCustom(name: "oracle-transport-test")
    window.apiSettingsViewModel.isOpenAIKeyValid = true
    window.promptManager.planningModelName = model.rawValue
    await window.oracleViewModel.startNewChatSession()
    let sessionID = try XCTUnwrap(window.oracleViewModel.currentSessionID)
    let stream = OracleControlledStream()
    window.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { _, _ in
        await stream.makeStream()
    }

    return OracleStreamingFixture(
        window: window,
        storageRoot: storageRoot,
        repositoryRoot: repositoryRoot,
        workspaceID: workspaceID,
        sessionID: sessionID,
        model: model,
        stream: stream
    )
}

@MainActor
private final class OracleProgressRecorder {
    private(set) var values: [String] = []

    func record(_ value: String) {
        values.append(value)
    }
}

@MainActor
private final class OracleLifecycleActivityRecorder {
    private(set) var kinds: [OracleMessageLifecycleActivityEvent.Kind] = []

    func record(_ event: OracleMessageLifecycleActivityEvent) {
        kinds.append(event.kind)
    }
}
