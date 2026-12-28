import Foundation
@testable import RepoPromptApp
import XCTest

final class OracleHeadlessRuntimeTests: XCTestCase {
    @MainActor
    func testExecuteAccumulatesStreamOutputAndClearsTabRegistration() async throws {
        let tabID = UUID()
        let streamID = UUID()
        var progressText: [String] = []

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    continuation.yield(
                        ChatStreamOutput(
                            text: "  Hello ",
                            reasoning: nil,
                            tokens: ChatTokenInfo(promptTokens: 1)
                        )
                    )
                    continuation.yield(
                        ChatStreamOutput(
                            text: "world  ",
                            reasoning: nil,
                            tokens: ChatTokenInfo(promptTokens: 2, completionTokens: 3, cost: 0.25),
                            terminalOutcome: .completed
                        )
                    )
                    continuation.finish()
                }
                return (streamID, stream)
            },
            cancelStream: { _ in },
            cleanupConversation: { _, _ in }
        )

        let output = try await runtime.execute(
            message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
            model: .claude4Sonnet,
            tabID: tabID,
            completionPolicy: .contextBuilderStrict,
            onProgress: { text, _ in progressText.append(text) }
        )

        XCTAssertEqual(output.text, "Hello world")
        XCTAssertEqual(output.tokenInfo.promptTokens, 2)
        XCTAssertEqual(output.tokenInfo.completionTokens, 3)
        XCTAssertEqual(output.tokenInfo.cost, 0.25)
        XCTAssertEqual(progressText, ["  Hello ", "  Hello world  "])
        XCTAssertFalse(runtime.hasActiveStream(for: tabID))
    }

    @MainActor
    func testExecuteKeepsTransportActivityOutOfSemanticContent() async throws {
        let tabID = UUID()
        let expected = "Line one\n\n  Indented café 🧪\nLine three reconnecting"
        var progressText: [String] = []

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    if let activity = AIQueriesService.transportActivityOutput(
                        for: AIStreamResult(type: "status", text: "Reconnecting... 1/5")
                    ) {
                        continuation.yield(activity)
                    }
                    continuation.yield(ChatStreamOutput(
                        text: "Line one\n\n  Indented café 🧪\n",
                        reasoning: nil,
                        tokens: ChatTokenInfo()
                    ))
                    if let activity = AIQueriesService.transportActivityOutput(
                        for: AIStreamResult(type: "status", text: "Retrying request")
                    ) {
                        continuation.yield(activity)
                    }
                    continuation.yield(ChatStreamOutput(
                        text: "Line three reconnecting",
                        reasoning: nil,
                        tokens: ChatTokenInfo(),
                        terminalOutcome: .completed
                    ))
                    continuation.finish()
                }
                return (UUID(), stream)
            },
            cancelStream: { _ in },
            cleanupConversation: { _, _ in }
        )

        let output = try await runtime.execute(
            message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
            model: .claude4Sonnet,
            tabID: tabID,
            completionPolicy: .contextBuilderStrict,
            onProgress: { text, _ in progressText.append(text) }
        )

        XCTAssertEqual(output.text, expected)
        XCTAssertEqual(progressText.last, expected)
        XCTAssertTrue(progressText.allSatisfy { !$0.contains("Reconnecting") && !$0.contains("Retrying") })
        XCTAssertFalse(runtime.hasActiveStream(for: tabID))
    }

    @MainActor
    func testStrictCompletedTransportOnlyStreamIsEmptyContent() async throws {
        let tabID = UUID()
        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    if let activity = AIQueriesService.transportActivityOutput(
                        for: AIStreamResult(type: "status", text: "Reconnecting... 1/5")
                    ) {
                        continuation.yield(activity)
                    }
                    continuation.yield(ChatStreamOutput(
                        text: "",
                        reasoning: nil,
                        tokens: ChatTokenInfo(),
                        terminalOutcome: .completed
                    ))
                    continuation.finish()
                }
                return (UUID(), stream)
            },
            cancelStream: { _ in },
            cleanupConversation: { _, _ in }
        )

        do {
            _ = try await runtime.execute(
                message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabID,
                completionPolicy: .contextBuilderStrict
            )
            XCTFail("Expected transport-only completion to have no semantic content")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .emptyProcessedContent)
        }
        XCTAssertFalse(runtime.hasActiveStream(for: tabID))
    }

    @MainActor
    func testStrictTerminalFailuresRemainTyped() async throws {
        let scenarios: [(String, ChatStreamTerminalOutcome?, OracleContextBuilderCompletionError)] = [
            ("partial", .incomplete(reason: "provider stopped"), .providerTerminatedIncomplete(reason: "provider stopped")),
            ("partial", nil, .streamEndedWithoutProviderCompletion),
            (oracleToolRequestReply, .completed, .toolRequestOnly)
        ]

        for (text, terminalOutcome, expectedError) in scenarios {
            let tabID = UUID()
            let runtime = OracleHeadlessRuntime(
                sendPrompt: { _, _ in
                    let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                        continuation.yield(ChatStreamOutput(
                            text: text,
                            reasoning: nil,
                            tokens: ChatTokenInfo(),
                            terminalOutcome: terminalOutcome
                        ))
                        continuation.finish()
                    }
                    return (UUID(), stream)
                },
                cancelStream: { _ in },
                cleanupConversation: { _, _ in }
            )

            do {
                _ = try await runtime.execute(
                    message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
                    model: .claude4Sonnet,
                    tabID: tabID,
                    completionPolicy: .contextBuilderStrict
                )
                XCTFail("Expected strict terminal failure")
            } catch let error as OracleContextBuilderCompletionError {
                XCTAssertEqual(error, expectedError)
            }
            XCTAssertFalse(runtime.hasActiveStream(for: tabID))
        }
    }

    @MainActor
    func testTimeoutWithOnlyAChatNameTagStaysAFailure() async throws {
        let tabID = UUID()
        let streamID = UUID()
        let timeoutGate = OracleHeadlessTimeoutTestGate()
        let cancellationRecorder = OracleHeadlessStreamCancellationRecorder()

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    continuation.yield(ChatStreamOutput(text: "<chatName=\"Only a name\"/>\n", reasoning: nil, tokens: ChatTokenInfo(promptTokens: 1)))
                }
                return (streamID, stream)
            },
            cancelStream: { id in
                await cancellationRecorder.record(id)
            },
            cleanupConversation: { _, _ in },
            timeout: .seconds(7),
            sleep: { _ in
                await timeoutGate.wait()
            }
        )

        let execution = Task { @MainActor in
            try await runtime.execute(
                message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabID,
                completionPolicy: .contextBuilderStrict
            )
        }

        try await Task.sleep(for: .milliseconds(50))
        await timeoutGate.release()
        do {
            _ = try await execution.value
            XCTFail("Expected the empty timeout to fail")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .emptyProcessedContent)
        }
        let cancelledStreamIDs = await cancellationRecorder.streamIDs()
        XCTAssertEqual(cancelledStreamIDs, [streamID])
        XCTAssertFalse(runtime.hasActiveStream(for: tabID))
    }

    @MainActor
    func testTimeoutPreservesAccumulatedTextAndAddsMarker() async throws {
        let tabID = UUID()
        let streamID = UUID()
        let progressReceived = expectation(description: "partial response received")
        let timeoutGate = OracleHeadlessTimeoutTestGate()
        let cancellationRecorder = OracleHeadlessStreamCancellationRecorder()

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    continuation.yield(
                        ChatStreamOutput(
                            text: "Partial headless answer",
                            reasoning: nil,
                            tokens: ChatTokenInfo(promptTokens: 4, completionTokens: 5)
                        )
                    )
                }
                return (streamID, stream)
            },
            cancelStream: { id in
                await cancellationRecorder.record(id)
            },
            cleanupConversation: { _, _ in },
            timeout: .seconds(7),
            sleep: { _ in
                await timeoutGate.wait()
            }
        )

        let execution = Task { @MainActor in
            try await runtime.execute(
                message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabID,
                completionPolicy: .contextBuilderStrict,
                onProgress: { _, _ in progressReceived.fulfill() }
            )
        }

        await fulfillment(of: [progressReceived], timeout: 1)
        await timeoutGate.release()
        let output = try await execution.value

        let expectedMarker =
            "[RepoPrompt: response ended after 7 s without completion; content above is partial]"
        XCTAssertEqual(output.text, "Partial headless answer\n\n\(expectedMarker)")
        XCTAssertEqual(output.timeout?.partialText, "Partial headless answer")
        XCTAssertEqual(output.timeout?.marker, expectedMarker)
        XCTAssertEqual(output.tokenInfo.promptTokens, 4)
        XCTAssertEqual(output.tokenInfo.completionTokens, 5)
        let cancelledStreamIDs = await cancellationRecorder.streamIDs()
        XCTAssertEqual(cancelledStreamIDs, [streamID])
        XCTAssertFalse(runtime.hasActiveStream(for: tabID))
    }

    @MainActor
    func testCancellingExecuteCancelsOnlyItsOwnStream() async throws {
        let tabA = UUID()
        let tabB = UUID()
        let streamIDA = UUID()
        let streamIDB = UUID()
        let (streamA, continuationA) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let (streamB, continuationB) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        addTeardownBlock {
            continuationA.finish()
            continuationB.finish()
        }
        let cancellationRecorder = OracleHeadlessStreamCancellationRecorder()
        let streamACancelled = expectation(description: "stream A cancelled")
        let firstChunkA = expectation(description: "call A reported its first chunk")
        let firstChunkB = expectation(description: "call B reported its first chunk")
        var progressA: [String] = []
        var progressB: [String] = []

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { message, _ in
                if message.systemPrompt == "A" {
                    return (streamIDA, streamA)
                }
                return (streamIDB, streamB)
            },
            cancelStream: { id in
                await cancellationRecorder.record(id)
                if id == streamIDA {
                    streamACancelled.fulfill()
                }
            },
            cleanupConversation: { _, _ in }
        )

        let executionA = Task { @MainActor in
            try await runtime.execute(
                message: AIMessage(systemPrompt: "A", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabA,
                completionPolicy: .contextBuilderStrict,
                onProgress: { text, _ in
                    progressA.append(text)
                    if progressA.count == 1 {
                        firstChunkA.fulfill()
                    }
                }
            )
        }
        let executionB = Task { @MainActor in
            try await runtime.execute(
                message: AIMessage(systemPrompt: "B", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabB,
                completionPolicy: .contextBuilderStrict,
                onProgress: { text, _ in
                    progressB.append(text)
                    if progressB.count == 1 {
                        firstChunkB.fulfill()
                    }
                }
            )
        }
        continuationA.yield(ChatStreamOutput(text: "A first ", reasoning: nil, tokens: ChatTokenInfo()))
        continuationB.yield(ChatStreamOutput(text: "B first ", reasoning: nil, tokens: ChatTokenInfo()))
        await fulfillment(of: [firstChunkA, firstChunkB], timeout: 5)
        XCTAssertTrue(runtime.hasActiveStream(for: tabA))
        XCTAssertTrue(runtime.hasActiveStream(for: tabB))

        executionA.cancel()
        do {
            _ = try await executionA.value
            XCTFail("Expected the cancelled call to throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
        await fulfillment(of: [streamACancelled], timeout: 5)

        let lateYield = continuationA.yield(ChatStreamOutput(text: "late chunk", reasoning: nil, tokens: ChatTokenInfo()))
        guard case .terminated = lateYield else {
            return XCTFail("Expected the cancelled call's stream to have ended, got \(lateYield)")
        }
        continuationA.finish()
        let cancelledAfterA = await cancellationRecorder.streamIDs()
        XCTAssertEqual(progressA, ["A first "])
        XCTAssertFalse(runtime.hasActiveStream(for: tabA))
        XCTAssertEqual(cancelledAfterA, [streamIDA])
        XCTAssertTrue(runtime.hasActiveStream(for: tabB))

        continuationB.yield(ChatStreamOutput(
            text: "answer",
            reasoning: nil,
            tokens: ChatTokenInfo(),
            terminalOutcome: .completed
        ))
        continuationB.finish()
        let outputB = try await executionB.value
        XCTAssertEqual(outputB.text, "B first answer")
        let cancelledAfterB = await cancellationRecorder.streamIDs()
        XCTAssertEqual(cancelledAfterB, [streamIDA])
        XCTAssertFalse(runtime.hasActiveStream(for: tabB))
    }

    @MainActor
    func testCancelledReadIsNotReportedAsAnUnfinishedAnswer() async throws {
        let tabID = UUID()
        let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
        let timeoutGate = OracleHeadlessTimeoutTestGate()
        addTeardownBlock {
            await timeoutGate.release()
            continuation.finish()
        }
        let firstChunk = expectation(description: "partial response received")

        let runtime = OracleHeadlessRuntime(
            sendPrompt: { _, _ in (UUID(), stream) },
            cancelStream: { _ in },
            cleanupConversation: { _, _ in },
            sleep: { _ in
                await timeoutGate.wait()
            }
        )

        let execution = Task { @MainActor in
            try await runtime.execute(
                message: AIMessage(systemPrompt: "system", userMessage: "prompt"),
                model: .claude4Sonnet,
                tabID: tabID,
                completionPolicy: .contextBuilderStrict,
                onProgress: { _, _ in firstChunk.fulfill() }
            )
        }
        continuation.yield(ChatStreamOutput(text: "Partial answer", reasoning: nil, tokens: ChatTokenInfo()))
        await fulfillment(of: [firstChunk], timeout: 5)

        execution.cancel()
        await timeoutGate.release()
        do {
            _ = try await execution.value
            XCTFail("Expected the cancelled call to throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
    }
}

private actor OracleHeadlessTimeoutTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor OracleHeadlessStreamCancellationRecorder {
    private var recordedStreamIDs: [ChatStreamID] = []

    func record(_ streamID: ChatStreamID) {
        recordedStreamIDs.append(streamID)
    }

    func streamIDs() -> [ChatStreamID] {
        recordedStreamIDs
    }
}
