import Foundation
@testable import RepoPromptApp
import XCTest

/// The app shuts the model polling services down when it quits, and a check's CLI may not outlive that.
final class ACPModelCheckShutdownTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // The app sets this when it quits. It shortens the wait between SIGTERM and SIGKILL.
        ProcessTermination.beginAppTerminationFastPath()
    }

    override func tearDown() {
        ProcessTermination.resetAppTerminationFastPath()
        super.tearDown()
    }

    func testCursorShutdownEndsTheProcessOfARunningCheck() async throws {
        for checksOnce in [false, true] {
            let cli = try StuckCLI(in: makeTestDirectory(), providerID: .cursor)
            let service = CursorACPModelPollingService(
                client: CursorACPControllerModelDiscoveryClient(providerFactory: { _, _ in cli.provider })
            )
            let check = Task {
                if checksOnce {
                    _ = try? await service.discoverOnce(workspacePath: nil)
                } else {
                    await service.refreshNow(workspacePath: nil)
                }
            }
            try await assertProcess(of: cli, endsWith: { await service.shutdown() }, "checksOnce: \(checksOnce)")
            await check.value
        }
    }

    func testGrokBuildShutdownEndsTheProcessOfARunningCheck() async throws {
        for checksOnce in [false, true] {
            let cli = try StuckCLI(in: makeTestDirectory(), providerID: .grokBuild)
            let service = GrokBuildACPModelPollingService(
                client: GrokBuildACPControllerModelDiscoveryClient(providerFactory: { _, _ in cli.provider })
            )
            let check = Task {
                if checksOnce {
                    _ = try? await service.discoverOnce(workspacePath: nil)
                } else {
                    await service.refreshNow(workspacePath: nil)
                }
            }
            try await assertProcess(of: cli, endsWith: { await service.shutdown() }, "checksOnce: \(checksOnce)")
            await check.value
        }
    }

    /// All OpenCode checks run through one queue, so one of them stands for all.
    func testOpenCodeShutdownEndsTheProcessOfARunningCheck() async throws {
        let cli = try StuckCLI(in: makeTestDirectory(), providerID: .openCode)
        let service = OpenCodeACPModelPollingService(
            client: OpenCodeACPControllerModelDiscoveryClient(providerFactory: { _, _ in cli.provider })
        )
        let check = Task { _ = try? await service.discoverOnce(workspacePath: nil) }
        try await assertProcess(of: cli, endsWith: { await service.shutdown() }, "")
        await check.value
    }

    func testShutdownGoesOnWithoutAStuckCheckAtItsLimit() async {
        let checks = ACPModelCheckRunner()
        let started = expectation(description: "check started")
        let (held, hold) = AsyncStream.makeStream(of: Void.self)
        let check = Task {
            try await checks.run {
                started.fulfill()
                // The check's cancellation doesn't reach a detached task.
                await Task.detached { for await _ in held {} }.value
            }
        }
        await fulfillment(of: [started], timeout: 10)

        let returned = expectation(description: "shutdown returned while the check was stuck")
        Task {
            await checks.shutdown(limit: .milliseconds(10))
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 10)

        hold.finish()
        _ = await check.result
    }

    private func assertProcess(
        of cli: StuckCLI,
        endsWith shutdown: () async -> Void,
        _ message: String,
        line: UInt = #line
    ) async throws {
        let pid = try await cli.pid()
        await shutdown()
        let ended = kill(pid, 0) == -1 && errno == ESRCH
        if !ended {
            kill(pid, SIGKILL)
        }
        XCTAssertTrue(ended, "The CLI was still running after the shutdown. \(message)", line: line)
    }
}

/// A CLI that takes the first request and never answers it. It ignores SIGTERM and the end of its input.
private struct StuckCLI {
    let provider: StartupTestACPProvider
    private let pidFile: URL

    init(in directory: URL, providerID: ACPProviderID) throws {
        pidFile = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("stuck_cli.py")
        try """
        #!/usr/bin/env python3
        import os, signal, sys

        sys.stdin.readline()
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        pid_file = os.environ["STUCK_CLI_PID_FILE"]
        with open(pid_file + ".new", "w") as file:
            file.write(str(os.getpid()))
        os.rename(pid_file + ".new", pid_file)
        while True:
            signal.pause()
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        provider = StartupTestACPProvider(
            providerID: providerID,
            commandPath: script.path,
            environment: ["STUCK_CLI_PID_FILE": pidFile.path]
        )
    }

    /// The process ID, once the CLI has taken the request.
    func pid() async throws -> pid_t {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(text) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(nil as pid_t?, "The CLI never received a request")
    }
}
