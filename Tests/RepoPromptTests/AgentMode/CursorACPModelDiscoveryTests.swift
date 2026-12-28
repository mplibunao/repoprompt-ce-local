import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class CursorACPModelDiscoveryTests: XCTestCase {
    func testControllerDiscoveryReturnsLiveParameterizedCursorSnapshotWithoutRegistryPublication() async throws {
        AgentACPModelRegistry.shared.test_reset(providerID: .cursor)
        defer { AgentACPModelRegistry.shared.test_reset(providerID: .cursor) }

        let workspace = try makeTestDirectory(name: "CursorACPModelDiscoveryTests")
        let scriptURL = try makeServerScript(in: workspace)
        let provider = CursorDiscoveryFakeProvider(commandPath: scriptURL.path)
        let client = CursorACPControllerModelDiscoveryClient(
            providerFactory: { _, _ in provider },
            controllerFactory: { provider, request in
                try ACPAgentSessionController(provider: provider, runRequest: request)
            }
        )

        let discovered = try await client.discoverModels(workspacePath: workspace.path)
        let snapshot = try XCTUnwrap(discovered)

        XCTAssertEqual(snapshot.currentModelRaw, "grok-4.6")
        XCTAssertEqual(snapshot.options.map(\.rawValue), ["grok-4.6", "composer-2.5", "claude-opus-4-5"])
        XCTAssertEqual(snapshot.modelParameterSets.map(\.baseModelRaw), ["grok-4.6", "composer-2.5"])
        XCTAssertEqual(
            snapshot.modelParameterSets.first?.parameters.map(\.configID),
            ["effort", "fast"]
        )
        XCTAssertNil(AgentACPModelRegistry.shared.currentSnapshot(for: .cursor))
    }

    func testControllerDiscoveryTimesOutWhenCursorWithholdsCatalogResponse() async throws {
        let workspace = try makeTestDirectory(name: "CursorACPModelDiscoveryTimeoutTests")
        let scriptURL = try makeServerScript(in: workspace)
        let provider = CursorDiscoveryFakeProvider(
            commandPath: scriptURL.path,
            environment: ["ACP_HANG_DISCOVERY": "1"]
        )
        let client = CursorACPControllerModelDiscoveryClient(
            providerFactory: { _, _ in provider },
            controllerFactory: { provider, request in
                try ACPAgentSessionController(
                    provider: provider,
                    runRequest: request,
                    requestTimeouts: .init(bootstrapSeconds: 1, operationalSeconds: 0.05)
                )
            }
        )

        do {
            _ = try await client.discoverModels(workspacePath: workspace.path)
            XCTFail("Expected Cursor discovery to time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cursor/list_available_models"))
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }
    }

    /// Cursor here answers neither the model request, the end of its input, nor SIGTERM.
    func testShutdownEndsTheCursorProcessOfARunningCheck() async throws {
        // The app sets this when it quits. It shortens the wait between SIGTERM and SIGKILL.
        ProcessTermination.beginAppTerminationFastPath()
        defer { ProcessTermination.resetAppTerminationFastPath() }

        let checks: [(name: String, run: @Sendable (CursorACPModelPollingService) async -> Void)] = [
            ("model polling", { _ = await $0.refreshNow(workspacePath: nil) }),
            ("Test Connection", { _ = try? await $0.discoverOnce(workspacePath: nil) })
        ]
        for check in checks {
            let workspace = try makeTestDirectory(name: "CursorACPModelPollingShutdownTests")
            let pidFile = workspace.appendingPathComponent("pid")
            let provider = try CursorDiscoveryFakeProvider(
                commandPath: makeServerScript(in: workspace).path,
                environment: ["ACP_STUCK_PID_FILE": pidFile.path]
            )
            let service = CursorACPModelPollingService(
                client: CursorACPControllerModelDiscoveryClient(providerFactory: { _, _ in provider })
            )
            let running = Task { await check.run(service) }
            let pid = try await cursorPID(in: pidFile)

            await service.shutdown()

            let ended = kill(pid, 0) == -1 && errno == ESRCH
            XCTAssertTrue(ended, "\(check.name): Cursor was still running after the shutdown")
            if !ended {
                kill(pid, SIGKILL)
            }
            await running.value
        }
    }

    func testShutdownGoesOnWithoutAStuckCheckAtItsLimit() async {
        let client = StuckDiscoveryClient()
        let service = CursorACPModelPollingService(client: client)
        let running = Task { await service.refreshNow(workspacePath: nil) }
        await fulfillment(of: [client.started], timeout: 10)

        let returned = expectation(description: "shutdown returned while the check was stuck")
        Task {
            await service.shutdown(limit: .milliseconds(10))
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 10)

        await client.release()
        _ = await running.value
    }

    private func cursorPID(in file: URL) async throws -> pid_t {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(nil as pid_t?, "Cursor never received the model request")
    }

    private func makeServerScript(in directory: URL) throws -> URL {
        let scriptURL = directory.appendingPathComponent("cursor_discovery_server.py")
        let script = #"""
        #!/usr/bin/env python3
        import json
        import os
        import signal
        import sys

        config_options = [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": "grok-4.6",
                "options": [{"value": "grok-4.6", "name": "Cursor Grok 4.6"}],
            },
            {
                "id": "effort",
                "name": "Effort",
                "category": "thought_level",
                "type": "select",
                "currentValue": "high",
                "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}],
            },
        ]

        available_models = [
            {
                "value": "grok-4.6",
                "name": "Cursor Grok 4.6",
                "configOptions": config_options[1:] + [{
                    "id": "fast",
                    "name": "Fast",
                    "category": "model_config",
                    "type": "select",
                    "currentValue": "true",
                    "options": [{"value": "false", "name": "Standard"}, {"value": "true", "name": "Fast"}],
                }],
            },
            {
                "value": "composer-2.5",
                "name": "Composer 2.5",
                "configOptions": [{
                    "id": "fast",
                    "name": "Fast",
                    "category": "model_config",
                    "type": "select",
                    "currentValue": "true",
                    "options": [{"value": "false", "name": "Standard"}, {"value": "true", "name": "Fast"}],
                }],
            },
            {
                "value": "claude-opus-4-5",
                "name": "Claude Opus 4.5",
                "configOptions": [{
                    "id": "thinking",
                    "name": "Thinking",
                    "category": "thought_level",
                    "type": "select",
                    "currentValue": "true",
                    "options": [{"value": "false", "name": "Off"}, {"value": "true", "name": "On"}],
                }],
            },
        ]

        for line in sys.stdin:
            request = json.loads(line)
            request_id = request.get("id")
            if request_id is None:
                continue
            method = request.get("method")
            if method == "initialize":
                result = {"agentCapabilities": {}}
            elif method == "session/new":
                result = {"sessionId": "cursor-discovery", "configOptions": config_options}
            elif method == "cursor/list_available_models":
                if os.environ.get("ACP_HANG_DISCOVERY") == "1":
                    continue
                pid_file = os.environ.get("ACP_STUCK_PID_FILE")
                if pid_file:
                    signal.signal(signal.SIGTERM, signal.SIG_IGN)
                    with open(pid_file + ".new", "w") as file:
                        file.write(str(os.getpid()))
                    os.rename(pid_file + ".new", pid_file)
                    while True:
                        signal.pause()
                result = {"models": available_models}
            elif method == "session/set_config_option":
                result = {"configOptions": config_options}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}), flush=True)
        """#
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }
}

/// A check that ignores its cancellation.
private actor StuckDiscoveryClient: CursorACPModelDiscoveryClient {
    nonisolated let started = XCTestExpectation(description: "check started")
    private var stuck: CheckedContinuation<Void, Never>?

    func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
        await withCheckedContinuation { continuation in
            stuck = continuation
            started.fulfill()
        }
        return nil
    }

    func release() {
        stuck?.resume()
        stuck = nil
    }
}

private struct CursorDiscoveryFakeProvider: ACPAgentProvider {
    let commandPath: String
    var environment: [String: String] = [:]

    let providerID: ACPProviderID = .cursor
    let supportsParameterizedModelPicker = true

    func modelParameterKind(for input: ACPModelParameterClassificationInput) -> ACPModelParameterKind? {
        CursorACPAgentProvider(config: CursorAgentConfig()).modelParameterKind(for: input)
    }

    func support(for _: ACPRunRequest) async -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for request: ACPRunRequest) throws -> ACPLaunchConfiguration {
        ACPLaunchConfiguration(
            providerID: providerID,
            command: commandPath,
            arguments: [],
            environment: environment,
            workingDirectory: request.workspacePath,
            additionalPathHints: [],
            enableDebugLogging: false
        )
    }

    func makeSessionConfiguration(
        for request: ACPRunRequest,
        mcpServer _: RepoPromptMCPServerConfiguration
    ) throws -> ACPSessionConfiguration {
        ACPSessionConfiguration(
            mode: .new,
            workingDirectory: request.workspacePath ?? FileManager.default.temporaryDirectory.path,
            mcpServers: []
        )
    }

    func buildPromptBlocks(for message: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        [["type": "text", "text": message.userMessage]]
    }

    func normalizeSessionUpdate(
        _: [String: Any],
        sessionID _: String
    ) -> [NormalizedAgentRuntimeEvent] {
        []
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }
}
