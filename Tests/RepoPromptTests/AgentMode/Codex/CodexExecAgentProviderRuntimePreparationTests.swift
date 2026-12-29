import Foundation
@testable import RepoPromptApp
import XCTest

final class CodexExecAgentProviderRuntimePreparationTests: XCTestCase {
    func testPrepareUsesRuntimeStateAuthorityAndMapsFailureBeforeMCPBootstrap() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexExecAgentProviderRuntimePreparationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("codex")
        try "#!/bin/sh\necho 'codex 0.159.0'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let recorder = PreparedRuntimeRecorder()
        let provider = CodexExecAgentProvider(
            config: .init(commandName: executable.path, additionalPathHints: []),
            runtimeStatePreparer: { runtime in
                recorder.record(runtime)
                throw RuntimePreparationFailure.conflict
            }
        )

        do {
            _ = try await provider.prepare()
            XCTFail("prepare must fail when isolated Codex state preparation fails")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("unable to prepare its isolated Codex state"))
            XCTAssertTrue(detail.contains("projection conflict"))
        } catch {
            XCTFail("Expected invalidConfiguration, got \(error)")
        }

        XCTAssertEqual(recorder.callCount, 1)
        XCTAssertEqual(recorder.runtime?.source, .externalOverride)
        XCTAssertEqual(recorder.runtime?.executableURL, executable)
    }

    /// Codex doesn't have the chosen model. The run fails after one launch and names that model. It
    /// doesn't start again on an older one.
    func testMissingModelFailsAfterOneLaunch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexExecAgentProviderRuntimePreparationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("codex")
        let launches = directory.appendingPathComponent("launches")
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo 'codex 0.159.0'; exit 0; fi
        echo "$@" >> '\(launches.path)'
        cat > /dev/null
        echo '{"type":"error","message":"model_not_found"}'
        exit 1
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let provider = CodexExecAgentProvider(
            config: .init(commandName: executable.path, additionalPathHints: [], modelString: "gpt-5.3-codex-high"),
            runtimeStatePreparer: { _ in },
            mcpServerPreparer: { _ in }
        )

        var texts: [String] = []
        do {
            for try await result in try await provider.streamAgentMessage(AgentMessage(userMessage: "Find the files.")) {
                texts.append(result.text ?? result.type)
            }
            XCTFail("The run ended without an error: \(texts)")
        } catch let AIProviderError.invalidConfiguration(detail) {
            XCTAssertTrue(detail.contains("`gpt-5.3-codex-high`"), detail)
            XCTAssertTrue(detail.contains("model_not_found"), detail)
        }
        await provider.dispose()

        let commands = try String(contentsOf: launches, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(commands.count, 1, "\(commands)")
        XCTAssertTrue(commands.first?.contains("gpt-5.3-codex") == true, "\(commands)")
        XCTAssertFalse(texts.contains { $0.contains("gpt-5.2") }, "\(texts)")
    }
}

private enum RuntimePreparationFailure: Error, LocalizedError {
    case conflict

    var errorDescription: String? {
        "projection conflict"
    }
}

private final class PreparedRuntimeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRuntime: CodexRuntimeAuthority.Runtime?
    private var recordedCallCount = 0

    func record(_ runtime: CodexRuntimeAuthority.Runtime) {
        lock.lock()
        recordedRuntime = runtime
        recordedCallCount += 1
        lock.unlock()
    }

    var runtime: CodexRuntimeAuthority.Runtime? {
        lock.lock()
        defer { lock.unlock() }
        return recordedRuntime
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedCallCount
    }
}
