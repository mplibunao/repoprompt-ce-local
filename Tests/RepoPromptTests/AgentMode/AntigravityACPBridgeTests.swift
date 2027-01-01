import Foundation
import os
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

/// Runs questions against a fake `agy` that answers the way the recorded one does.
final class AntigravityACPBridgeTests: XCTestCase {
    override func tearDown() {
        AgentACPModelRegistry.shared.test_reset(providerID: .antigravity)
        super.tearDown()
    }

    func testThePromptGoesOutAfterModeAndModelAreSet() async throws {
        for model in [FakeAgy.model, FakeAgy.modelWithoutLevel, FakeAgy.currentModel] {
            let agy = try FakeAgy(.answers, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))

            let completion = try await agy.ask(model)

            XCTAssertEqual(completion.text, "The answer.", model)
            XCTAssertEqual(completion.completionOutcome, .completed, model)
            let requests = try agy.requests()
            XCTAssertEqual(requests.map(\.method), [
                "initialize", "session/new", "session/set_config_option", "session/set_config_option", "session/prompt"
            ], model)
            XCTAssertEqual(requests.compactMap { $0.params["value"] as? String }, ["default", model])
        }
    }

    func testNothingIsSentWhenModeOrModelIsNotConfirmed() async throws {
        for behavior in [FakeAgy.Behavior.modelChangeResetsMode, .listsNoModes, .confirmsAnotherLevel] {
            let agy = try FakeAgy(behavior, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))

            do {
                _ = try await agy.ask()
                XCTFail("The question was answered: \(behavior)")
            } catch {}

            let methods = try agy.requests().map(\.method)
            XCTAssertTrue(methods.contains("session/set_config_option"), "\(behavior)")
            XCTAssertFalse(methods.contains("session/prompt"), "\(behavior)")
        }
    }

    func testSessionNewSignInFailureTellsTheUserToSignIn() async throws {
        let agy = try FakeAgy(.notSignedIn, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))

        do {
            _ = try await agy.ask()
            XCTFail("The question was answered.")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("Run `agy` in a terminal and sign in."), detail)
        }

        XCTAssertFalse(try agy.requests().contains { $0.method == "session/prompt" })
    }

    func testAPermissionRequestIsApprovedOnceAndTheRunGoesOn() async throws {
        let agy = try FakeAgy(.asksForPermission, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))

        let completion = try await agy.ask()

        let answer = try XCTUnwrap(agy.messages().first { $0["id"] as? String == "permission" })
        let outcome = (answer["result"] as? [String: Any])?["outcome"] as? [String: String]
        XCTAssertEqual(outcome, ["outcome": "selected", "optionId": "allow"])
        XCTAssertEqual(completion.text, "The answer.")
        XCTAssertEqual(completion.completionOutcome, .completed)
    }

    func testTheLaunchNamesTheFoldersAndAddsOnlyGitVariables() async throws {
        let directory = try makeTestDirectory(name: "AntigravityACPBridgeTests")
        let agy = try FakeAgy(.answers, in: directory)
        let second = directory.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let executable = try await agy.resolver.resolve()
        let request = { (folder: URL) in
            ACPRunRequest(
                agentKind: nil,
                modelString: nil,
                workspacePath: folder.path,
                resumeSessionID: nil,
                attachments: [],
                taskLabelKind: nil
            )
        }

        let launch = try AntigravityACPAgentProvider(executable: executable, additionalFolders: [second.path])
            .makeLaunchConfiguration(for: request(directory))

        XCTAssertEqual(launch.command, FileSystemService.realpathString(agy.script.path))
        XCTAssertEqual(launch.arguments, ["acp", "--add-dir", second.path])
        XCTAssertEqual(launch.environment, ["GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1"])
        XCTAssertEqual(launch.workingDirectory, directory.path)

        let missing = directory.appendingPathComponent("missing")
        for (folder, additional) in [(missing, []), (directory, [missing.path])] {
            XCTAssertThrowsError(
                try AntigravityACPAgentProvider(executable: executable, additionalFolders: additional)
                    .makeLaunchConfiguration(for: request(folder))
            ) { error in
                XCTAssertTrue(error.localizedDescription.contains(missing.path), error.localizedDescription)
            }
        }
    }

    func testCancellingTheQuestionEndsTheProcess() async throws {
        let agy = try FakeAgy(.neverAnswers, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))
        let question = Task { try await agy.ask() }
        try await waitUntil("the prompt arrives") { try agy.requests().contains { $0.method == "session/prompt" } }
        let pid = try agy.pid()
        defer { kill(pid, SIGKILL) }
        XCTAssertEqual(kill(pid, 0), 0)

        question.cancel()

        try await waitUntil("the process ends") { kill(pid, 0) == -1 && errno == ESRCH }
    }

    func testRawMessagesOnStderrDoNotReachDiagnostics() async throws {
        let agy = try FakeAgy(.neverAnswers, in: makeTestDirectory(name: "AntigravityACPBridgeTests"))
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let question = Task {
            try await agy.ask { event in
                if case let .stderrLine(line) = event {
                    lines.withLock { $0.append(line) }
                }
            }
        }
        defer { question.cancel() }

        // The fake writes this line after the raw message.
        try await waitUntil("the ordinary line arrives") { lines.withLock { $0.contains("An ordinary line.") } }

        XCTAssertEqual(lines.withLock { $0 }, ["An ordinary line."])
    }

    private func waitUntil(_ what: String, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                return try XCTUnwrap(nil, "Timed out before \(what)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private struct FakeAgy {
    enum Behavior: String {
        case answers
        /// Changing the model switches the mode back to one that doesn't ask.
        case modelChangeResetsMode
        case listsNoModes
        /// Sets the model with the thinking level "high", whichever was asked for.
        case confirmsAnotherLevel
        /// Runs a command before its answer, and offers a lasting approval first.
        case asksForPermission
        case neverAnswers
        /// Refuses to open a session, with the error code that ACP reserves for a missing sign-in.
        case notSignedIn
    }

    static let model = "gemini-4-hydrogen-low"
    static let modelWithoutLevel = "gemini-pro-orchestrator"
    /// The model that a new session reports as current.
    static let currentModel = "gemini-4-neon-high"

    let script: URL
    private let folder: URL
    private let record: URL

    var resolver: AntigravityLaunchResolver {
        let path = folder.path
        return AntigravityLaunchResolver(environment: { ["PATH": path] })
    }

    init(_ behavior: Behavior, in folder: URL) throws {
        self.folder = folder
        script = folder.appendingPathComponent("agy")
        record = folder.appendingPathComponent("received.jsonl")
        try Data().write(to: record)
        try Self.source
            .replacingOccurrences(of: "__BEHAVIOR__", with: behavior.rawValue)
            .replacingOccurrences(of: "__RECORD__", with: record.path)
            .replacingOccurrences(of: "__WITHOUT_LEVEL__", with: Self.modelWithoutLevel)
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    func ask(
        _ model: String = Self.model,
        diagnosticSink: ACPAgentSessionController.DiagnosticSink? = nil
    ) async throws -> AICompletionResult {
        let bridge = AntigravityACPBridge.make(
            model: model,
            workingFolder: folder.path,
            launchResolver: resolver,
            diagnosticSink: diagnosticSink
        )
        var collector = OracleAnswerCollector()
        for try await result in try await bridge.streamAgentMessage(AgentMessage(userMessage: "A question.")) {
            _ = try collector.take(result)
        }
        return collector.completion()
    }

    /// Every message the fake received, after a first line with its process ID.
    func messages() throws -> [[String: Any]] {
        try String(contentsOf: record, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    /// Without notifications: the app's shutdown sends a `session/cancel` that the fake can still receive.
    func requests() throws -> [(method: String, params: [String: Any])] {
        try messages().filter { $0["id"] != nil }.compactMap { message in
            (message["method"] as? String).map { ($0, message["params"] as? [String: Any] ?? [:]) }
        }
    }

    func pid() throws -> pid_t {
        try pid_t(XCTUnwrap(messages().first?["pid"] as? Int))
    }

    private static let source = #"""
    #!/usr/bin/env python3
    import json, os, signal, sys

    BEHAVIOR = "__BEHAVIOR__"
    SESSION = "fake-session"
    LEVELS = ["low", "high"]
    WITHOUT_LEVEL = "__WITHOUT_LEVEL__"
    state = {"model": "gemini-4-neon", "level": "high", "mode": "auto"}

    def record(message):
        # One write per line, so that a reader never sees half of one.
        with open("__RECORD__", "ab", buffering=0) as file:
            file.write((json.dumps(message) + "\n").encode())

    def send(message):
        print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)

    def update(**fields):
        send({"method": "session/update", "params": {"sessionId": SESSION, "update": fields}})

    def say(text):
        update(sessionUpdate="agent_message_chunk", content={"type": "text", "text": text})

    def select(name, current, values):
        return {"id": name, "category": name, "type": "select", "currentValue": current,
                "options": [{"value": value, "name": value} for value in values]}

    def options():
        listed = [select("model", state["model"], ["gemini-4-neon", "gemini-4-hydrogen", WITHOUT_LEVEL])]
        if state["model"] != WITHOUT_LEVEL:
            listed.append(select("thought_level", state["level"], LEVELS))
        if BEHAVIOR != "listsNoModes":
            listed.append(select("mode", state["mode"], ["default", "auto"]))
        return listed

    def set_option(name, value):
        if name == "mode":
            state["mode"] = value
            return
        if value == WITHOUT_LEVEL:
            state["model"] = value
        else:
            state["model"], level = value.rsplit("-", 1)
            state["level"] = "high" if BEHAVIOR == "confirmsAnotherLevel" else level
        if BEHAVIOR == "modelChangeResetsMode":
            state["mode"] = "auto"

    def run_command():
        call = {"toolCallId": "call-1", "name": "run_command", "kind": "execute", "title": "make test",
                "rawInput": {"CommandLine": "make test", "WaitMsBeforeAsync": 5000, "toolSummary": "Run the tests"}}
        say("Let me run the tests.")
        update(sessionUpdate="tool_call", status="in_progress", **call)
        update(sessionUpdate="tool_call_update", status="pending", **call)
        send({"id": "permission", "method": "session/request_permission", "params": {
            "sessionId": SESSION, "toolCall": {"status": "pending", **call}, "options": [
                {"optionId": "always", "name": "Always allow", "kind": "allow_always"},
                {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
        answer = json.loads(sys.stdin.readline())
        record(answer)
        allowed = answer["result"]["outcome"].get("optionId") in ("always", "allow")
        update(sessionUpdate="tool_call_update", status="completed" if allowed else "failed", **call)
        return allowed

    record({"pid": os.getpid()})
    print("I0101 12:00:00.000000 1 local_connection.py:10] RAW WS MSG: a secret", file=sys.stderr, flush=True)
    print("An ordinary line.", file=sys.stderr, flush=True)

    for line in sys.stdin:
        message = json.loads(line)
        record(message)
        method, params = message.get("method"), message.get("params", {})
        result = {}
        if method == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}, "authMethods": [{"id": "oauth-personal"}]}
        elif method == "session/new" and BEHAVIOR == "notSignedIn":
            send({"id": message["id"], "error": {"code": -32000, "message": "The request was refused."}})
            continue
        elif method == "session/new":
            result = {"sessionId": SESSION, "configOptions": options(), "models": {
                "currentModelId": "gemini-4-neon-high", "availableModels": [
                    {"modelId": f"{model}-{level}", "name": f"{model} ({level})"}
                    for model in ["gemini-4-neon", "gemini-4-hydrogen"] for level in LEVELS
                ] + [{"modelId": WITHOUT_LEVEL, "name": WITHOUT_LEVEL}]}}
        elif method == "session/set_config_option":
            # Like the real one, the fake reports the old values before it answers.
            update(sessionUpdate="config_option_update", configOptions=options())
            set_option(params["configId"], params["value"])
            result = {"configOptions": options()}
        elif method == "session/prompt":
            while BEHAVIOR == "neverAnswers":
                signal.pause()
            # Like the real one, the fake ends the turn without an answer after a refusal.
            if BEHAVIOR != "asksForPermission" or run_command():
                say("The answer.")
            result = {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 2}}
        if "id" in message:
            send({"id": message["id"], "result": result})
    """#
}
