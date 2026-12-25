import Foundation
@testable import RepoPromptApp
import XCTest

/// Issue #4: a provider lane that is receiving data reports transport activity, which renews the
/// Context Builder inactivity budget, only while its completion is pending. Cancelling a pending
/// Claude Code completion also stops the child process it started.
@MainActor
final class ProviderTransportActivityTests: XCTestCase {
    func testPendingCompletionOrdersReportedActivityBeforeTerminalOutput() async throws {
        let cases: [(label: String, outcome: AIProviderCompletionOutcome, terminalType: String, stopReason: String?)] = [
            ("completed", .completed, "message_stop", nil),
            ("incomplete", .incomplete(reason: "max_tokens"), AIStreamResult.incompleteType, "max_tokens")
        ]
        let answer = "  first block\nsecond block\n"
        for testCase in cases {
            let label = testCase.label
            // The completion settles as soon as it reports, so an activity result that isn't yielded
            // during the report lands after settlement output or not at all.
            let stream = ProviderPendingCompletionStream.make { report in
                report()
                return AICompletionResult(
                    text: answer,
                    promptTokens: 3,
                    completionTokens: 5,
                    cost: 0.01,
                    completionOutcome: testCase.outcome
                )
            }
            var iterator = stream.makeAsyncIterator()

            let activity = try await iterator.next()
            XCTAssertEqual(activity?.type, AIStreamResult.transportActivityType, label)
            let content = try await iterator.next()
            XCTAssertEqual(content?.type, "content", label)
            XCTAssertEqual(content?.text, answer, label)
            let terminal = try await iterator.next()
            XCTAssertEqual(terminal?.type, testCase.terminalType, label)
            XCTAssertEqual(terminal?.stopReason, testCase.stopReason, label)
            XCTAssertEqual(terminal?.promptTokens, 3, label)
            XCTAssertEqual(terminal?.completionTokens, 5, label)
            XCTAssertEqual(terminal?.cost, 0.01, label)
            let end = try await iterator.next()
            XCTAssertNil(end, "\(label): output followed the terminal result")
        }
    }

    func testPendingCompletionFailureStopsActivityAndPreservesError() async throws {
        let stream = ProviderPendingCompletionStream.make { report in
            report()
            throw AIProviderError.invalidResponse(detail: "child exited 1")
        }
        var iterator = stream.makeAsyncIterator()
        let activity = try await iterator.next()
        XCTAssertEqual(activity?.type, AIStreamResult.transportActivityType)

        do {
            let event = try await iterator.next()
            XCTFail("expected the completion's error, got \(String(describing: event?.type))")
        } catch let AIProviderError.invalidResponse(detail) {
            XCTAssertEqual(detail, "child exited 1")
        } catch {
            XCTFail("expected the completion's error, got \(error)")
        }
    }

    func testConsumerCancellationCancelsPendingRequest() async {
        let completion = ControlledCompletion()
        addTeardownBlock { completion.release() }
        let stream = ProviderPendingCompletionStream.make { _ in try await completion.wait() }
        let consumed = Locked<ConsumedStream?>(nil)
        let consumer = Task {
            let result = await ConsumedStream.consume(stream)
            consumed.withValue { $0 = result }
        }
        // The completion starts on the first pull, so the consumer is now inside that pull.
        let started = await Self.waitUntil { completion.isStarted }
        XCTAssertTrue(started, "the first pull never started the completion")

        consumer.cancel()
        let returned = await Self.waitUntil { consumed.withValue { $0 } != nil }
        XCTAssertTrue(returned, "the cancelled pull waited for the completion to return")
        let result = consumed.withValue { $0 }
        XCTAssertEqual(result?.eventTypes, [])
        XCTAssertTrue(
            result?.error is CancellationError,
            "the cancelled pull ended with \(String(describing: result?.error)) instead of cancellation"
        )
        let cancelled = await Self.waitUntil { completion.wasCancelled }
        XCTAssertTrue(cancelled, "the consumer's cancellation didn't reach the completion")
    }

    func testConsumerCancelledBeforeFirstPullStartsNoRequest() async {
        let started = Locked(false)
        let stream = ProviderPendingCompletionStream.make { report in
            started.withValue { $0 = true }
            report()
            return AICompletionResult(text: "answer")
        }
        let consumer = Task { () -> ConsumedStream in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ConsumedStream.consume(stream)
        }
        let result = await consumer.value

        XCTAssertEqual(result.eventTypes, [], "a consumer cancelled before its first pull received output")
        // The stream may end normally here; it must not deliver an answer or another error.
        XCTAssertTrue(
            result.error == nil || result.error is CancellationError,
            String(describing: result.error)
        )
        // A completion started eagerly runs on its own task, which may not have been scheduled yet when
        // the consumer returns, so give it time to start before concluding it never will.
        let startedLate = await Self.waitUntil(timeout: .milliseconds(200)) { started.withValue { $0 } }
        XCTAssertFalse(startedLate, "a consumer cancelled before its first pull started the completion")
    }

    func testReleasingStartedStreamCancelsPendingRequest() async throws {
        let completion = ControlledCompletion()
        addTeardownBlock { completion.release() }
        var stream: AsyncThrowingStream<AIStreamResult, Error>? = ProviderPendingCompletionStream.make { report in
            report()
            return try await completion.wait()
        }
        var iterator = stream?.makeAsyncIterator()
        stream = nil
        let activity = try await iterator?.next()
        XCTAssertEqual(activity?.type, AIStreamResult.transportActivityType, "the first pull didn't start the completion")
        XCTAssertFalse(completion.wasCancelled)

        iterator = nil
        let cancelled = await Self.waitUntil { completion.wasCancelled }
        XCTAssertTrue(cancelled, "releasing the started stream left its completion running")
    }

    func testReceivedBytesThrottleUsesInclusiveInterval() {
        var throttle = ProviderTransportActivityThrottle()
        let origin = ContinuousClock.now

        XCTAssertTrue(throttle.shouldEmit(at: origin), "the first receipt")
        XCTAssertFalse(throttle.shouldEmit(at: origin.advanced(by: .seconds(-3))), "an older receipt")
        // Had the older receipt moved the last emission back, this receipt would emit.
        XCTAssertFalse(throttle.shouldEmit(at: origin.advanced(by: .seconds(2))))
        XCTAssertFalse(throttle.shouldEmit(at: origin.advanced(by: .milliseconds(4999))))
        // Had a suppressed receipt moved the last emission forward, the boundary would not emit.
        XCTAssertTrue(throttle.shouldEmit(at: origin.advanced(by: .seconds(5))), "the inclusive boundary")
        XCTAssertFalse(throttle.shouldEmit(at: origin.advanced(by: .milliseconds(9999))))
        XCTAssertTrue(throttle.shouldEmit(at: origin.advanced(by: .seconds(10))))
    }

    func testCustomOpenAIKeepaliveReportsActivityBeforeContent() async throws {
        let host = "keepalive-\(UUID().uuidString.lowercased()).invalid"
        let answerGate = GatedKeepaliveSSEURLProtocol.register(host: host)
        addTeardownBlock { GatedKeepaliveSSEURLProtocol.unregister(host: host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GatedKeepaliveSSEURLProtocol.self]
        let provider = CustomOpenAIProvider(
            baseURL: "https://\(host)/v1",
            apiKey: "key",
            defaultModel: "keepalive-model",
            streamingHttpClient: DefaultHTTPClient(configuration: configuration)
        )
        let stream = try await provider.streamMessage(
            AIMessage(systemPrompt: "system", userMessage: "question"),
            model: .customProvider(name: "keepalive", provider: "keepalive", model: "keepalive-model"),
            maxTokens: nil
        )
        let received = Locked<[AIStreamResult]>([])
        let end = Locked<(ended: Bool, error: Error?)>((false, nil))
        let consumer = Task {
            var failure: Error?
            do {
                for try await event in stream {
                    received.withValue { $0.append(event) }
                }
            } catch {
                failure = error
            }
            end.withValue { $0 = (true, failure) }
        }
        addTeardownBlock { consumer.cancel() }

        // Only the keepalive comment has arrived, so it alone must produce the activity.
        let reported = await Self.waitUntil { received.withValue { !$0.isEmpty } }
        XCTAssertTrue(reported, "the keepalive comment didn't report activity")
        XCTAssertEqual(received.withValue { $0.map(\.type) }, [AIStreamResult.transportActivityType])

        answerGate.open()
        let ended = await Self.waitUntil { end.withValue { $0.ended } }
        XCTAssertTrue(ended, "the stream didn't end after the answer arrived")
        XCTAssertNil(end.withValue { $0.error })
        let answer = received.withValue { $0 }.filter { $0.type != AIStreamResult.transportActivityType }
        XCTAssertEqual(answer.map(\.type), ["content", "message_stop"])
        XCTAssertEqual(answer.first?.text, "answer")
    }

    func testClaudeCancellationBeforeRegistrationStopsChildAfterDisposalMissesIt() async throws {
        let child = ClaudeChildFixture()
        let observed = Locked<(cancelledBeforeRegistration: Bool, runningAfterDisposal: Bool)?>(nil)
        // Cancels and disposes of the request while its child exists but isn't registered yet.
        // Disposal then finds nothing to stop, as when a request is cancelled during its launch.
        let provider = try makeSleepingClaudeProvider(for: child) { pid in
            child.consumer.withValue { $0 }?.cancel()
            let cancelled = await Self.waitUntil { Task.isCancelled }
            // Production disposes from a task that isn't cancelled.
            await Task { await child.provider.withValue { $0 }?.dispose() }.value
            observed.withValue { $0 = (cancelled, Self.childIsRunning(pid)) }
        }
        let stream = try await provider.streamMessage(
            AIMessage(systemPrompt: "system", userMessage: "question"),
            model: .claudeCode,
            maxTokens: nil
        )
        let consumer = Task { _ = await ConsumedStream.consume(stream) }
        child.consumer.withValue { $0 = consumer }

        _ = await Self.waitUntil(timeout: Self.launchTimeout) { observed.withValue { $0 } != nil }
        let pid = try XCTUnwrap(child.recordedProcessID, "the registration hook never ran")
        let facts = try XCTUnwrap(observed.withValue { $0 }, "the registration hook never finished")
        XCTAssertTrue(facts.cancelledBeforeRegistration, "the consumer's cancel didn't reach the completion before registration")
        XCTAssertTrue(facts.runningAfterDisposal, "the child wasn't running after disposal, so disposal's miss isn't shown")
        let gone = await Self.waitUntil { Self.childIsGone(pid) }
        XCTAssertTrue(gone, "a child registered after its request was cancelled and disposed of kept running")
    }

    func testClaudeCancellationDuringAnswerStopsChildWithoutDisposal() async throws {
        let child = ClaudeChildFixture()
        let provider = try makeSleepingClaudeProvider(for: child)
        let stream = try await provider.streamMessage(
            AIMessage(systemPrompt: "system", userMessage: "question"),
            model: .claudeCode,
            maxTokens: nil
        )
        let received = Locked<[String]>([])
        let consumer = Task {
            do {
                for try await event in stream {
                    received.withValue { $0.append(event.type) }
                }
            } catch {}
        }
        child.consumer.withValue { $0 = consumer }

        // Activity comes only from the registered child's stdout.
        let reported = await Self.waitUntil(timeout: Self.launchTimeout) {
            received.withValue { $0.contains(AIStreamResult.transportActivityType) }
        }
        XCTAssertTrue(reported, "the child's output never reported activity")
        let pid = try XCTUnwrap(child.recordedProcessID, "the registration hook never ran")
        XCTAssertTrue(Self.childIsRunning(pid), "the child exited before the cancel")

        consumer.cancel()
        let gone = await Self.waitUntil { Self.childIsGone(pid) }
        XCTAssertTrue(gone, "cancelling the request left its child running")
    }
}

private extension ProviderTransportActivityTests {
    /// The first launch in a test process may run the login shell to capture its environment.
    static let launchTimeout: Duration = .seconds(30)

    /// Builds a real Claude Code provider whose runner starts `/bin/sh` in place of `claude`, and
    /// stores it in `child.provider`. The script prints one stream-json line, then replaces itself
    /// with `sleep 30`. The process ID stays the same, and a child that nothing stops still exits
    /// within 30 seconds. Neither reads stdin, so retiring stdin alone can't end the child. The
    /// runner's registration hook records the child's process ID, then runs `beforeRegistration`.
    func makeSleepingClaudeProvider(
        for child: ClaudeChildFixture,
        beforeRegistration: @escaping @Sendable (pid_t) async -> Void = { _ in }
    ) throws -> ClaudeCodeProvider {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderTransportActivityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        var config = CLIProcessConfiguration(
            command: "/bin/sh",
            workingDirectory: root.path,
            additionalPaths: [],
            // `sh -c` takes the provider's arguments as positional parameters, which the script ignores.
            commandSuffix: ["-c", #"printf '%s\n' '{"type":"system","subtype":"init"}'; exec /bin/sleep 30"#, "sh"],
            shellLookupMode: .disabled
        )
        config.testHooks = CLIProcessRunnerTestHooks(beforeProcessRegistration: { pid in
            child.processID.withValue { $0 = pid }
            await beforeRegistration(pid)
        })
        let provider = ClaudeCodeProvider(
            defaultRequestTimeout: 60,
            runner: CLIProcessRunner(config: config),
            configService: MCPConfigExportService(
                identity: .repoPromptCE(.debug),
                configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true)
            )
        )
        child.provider.withValue { $0 = provider }

        // The runner reaps the child, so teardown only asks for it to stop and waits.
        addTeardownBlock { @MainActor in
            child.consumer.withValue { $0 }?.cancel()
            await child.provider.withValue { $0 }?.dispose()
            if let pid = child.recordedProcessID {
                _ = await Self.waitUntil { Self.childIsGone(pid) }
            }
            // The provider's runner stores the hook, and the hook captures this fixture. Clearing
            // the boxes breaks that cycle.
            child.provider.withValue { $0 = nil }
            child.consumer.withValue { $0 = nil }
        }
        return provider
    }

    /// The child hasn't exited. `kill(pid, 0)` can't show this, because it also succeeds for a
    /// child that has exited and hasn't been reaped. This check leaves the exit status to the
    /// runner's wait task.
    nonisolated static func childIsRunning(_ pid: pid_t) -> Bool {
        !ProcessTermination.childIsTerminalOrAlreadyReaped(pid)
    }

    /// The child is dead and reaped.
    nonisolated static func childIsGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    /// Polls a condition another task makes true; the timeout bounds a broken stream.
    static func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return true
            }
            try? await clock.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

/// The provider, consumer, and child of one Claude Code request. The runner's registration hook is
/// configured before the provider and consumer exist, so it reads them from here.
private final class ClaudeChildFixture: Sendable {
    let provider = Locked<ClaudeCodeProvider?>(nil)
    let consumer = Locked<Task<Void, Never>?>(nil)
    let processID = Locked<pid_t?>(nil)

    /// `nil` until the hook has recorded a positive process ID, because `kill(0, 0)` always succeeds.
    var recordedProcessID: pid_t? {
        processID.withValue { $0 }.flatMap { $0 > 0 ? $0 : nil }
    }
}

/// What a consumer saw: the result types in order, then the error that ended the stream, if any.
private struct ConsumedStream {
    var eventTypes: [String] = []
    var error: Error?

    static func consume(_ stream: AsyncThrowingStream<AIStreamResult, Error>) async -> ConsumedStream {
        var consumed = ConsumedStream()
        do {
            for try await event in stream {
                consumed.eventTypes.append(event.type)
            }
        } catch {
            consumed.error = error
        }
        return consumed
    }
}

/// A completion that ignores cancellation: it records that its task was cancelled but stays pending
/// until the test releases it, then throws `CancellationError`. It also records when it starts
/// waiting.
private final class ControlledCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AICompletionResult, Error>?
    private var started = false
    private var cancelled = false
    private var released = false

    var isStarted: Bool {
        lock.withLock { started }
    }

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    func wait() async throws -> AICompletionResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AICompletionResult, Error>) in
                let releasedBeforeWaiting = lock.withLock { () -> Bool in
                    started = true
                    if released {
                        return true
                    }
                    self.continuation = continuation
                    return false
                }
                if releasedBeforeWaiting {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            // Runs at once when the task was cancelled before the wait began.
            lock.withLock { cancelled = true }
        }
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<AICompletionResult, Error>? in
            released = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

/// Serves a streaming chat completion in two parts: a keepalive comment as soon as loading starts,
/// then the answer once the test opens the gate registered for the request's host.
private final class GatedKeepaliveSSEURLProtocol: URLProtocol {
    private static let keepalive = Data(": keep-alive\n\n".utf8)
    private static let answer = Data("""
    data: {"choices":[{"delta":{"content":"answer"},"index":0,"finish_reason":null}]}

    data: [DONE]

    """.utf8)
    private static let gates = Locked<[String: AnswerGate]>([:])

    private var gate: AnswerGate?
    /// Set and read only on the loading thread, where `stopLoading` and `deliverAnswer` both run.
    private var stopped = false

    static func register(host: String) -> AnswerGate {
        let gate = AnswerGate()
        gates.withValue { $0[host] = gate }
        return gate
    }

    static func unregister(host: String) {
        gates.withValue { $0.removeValue(forKey: host) }?.cancel()
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let gate = url.host.flatMap({ host in Self.gates.withValue { $0[host] } }),
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/event-stream"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        self.gate = gate
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.keepalive)
        // The loading system expects client calls on the thread, and in the run-loop mode, that
        // started loading.
        let thread = Thread.current
        let modes = [RunLoop.current.currentMode?.rawValue ?? RunLoop.Mode.default.rawValue]
        gate.whenOpen { [weak self] in
            guard let self else { return }
            perform(#selector(deliverAnswer), on: thread, with: nil, waitUntilDone: false, modes: modes)
        }
    }

    override func stopLoading() {
        stopped = true
        gate?.cancel()
    }

    @objc private func deliverAnswer() {
        // A delivery the gate released before the stop can still arrive after it.
        guard !stopped else { return }
        client?.urlProtocol(self, didLoad: Self.answer)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// Holds one response's answer until the test opens it.
    final class AnswerGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var delivery: (() -> Void)?

        func open() {
            let delivery = lock.withLock { () -> (() -> Void)? in
                isOpen = true
                defer { self.delivery = nil }
                return self.delivery
            }
            delivery?()
        }

        /// Runs `delivery` when the gate opens, or at once when it is already open.
        func whenOpen(_ delivery: @escaping () -> Void) {
            let deliverNow = lock.withLock { () -> Bool in
                if isOpen {
                    return true
                }
                self.delivery = delivery
                return false
            }
            if deliverNow {
                delivery()
            }
        }

        /// Drops a delivery the gate hasn't released.
        func cancel() {
            lock.withLock { delivery = nil }
        }
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withValue<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}
