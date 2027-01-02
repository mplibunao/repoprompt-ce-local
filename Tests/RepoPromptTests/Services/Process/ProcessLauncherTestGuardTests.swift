import Foundation
@testable import RepoPromptApp
import XCTest

/// Tests run in the developer's account, where the provider CLIs can be installed and signed in.
final class ProcessLauncherTestGuardTests: XCTestCase {
    func testATestStartsOnlyTheProviderCLIsItWrote() throws {
        // None of these paths exists, so without the guard each launch fails with ENOENT.
        for (command, expected) in [
            ("/missing/bin/cursor-agent", EPERM),
            ("/missing/share/claude/versions/2.1", EPERM),
            ("/missing/.grok/downloads/grok-macos-aarch64", EPERM),
            ("/missing/node_modules/opencode-ai/bin/opencode.exe", EPERM),
            ("/missing/antigravity-cli/.homebrew-command-wrappers/agy", EPERM),
            ("/missing/.codex/worktrees/app/bin/git", ENOENT)
        ] {
            XCTAssertThrowsError(try spawn(command), command) { error in
                guard case let .spawnFailed(errno) = error as? ProcessLauncherError else { return XCTFail("\(command): \(error)") }
                XCTAssertEqual(errno, expected, command)
            }
        }

        let supplied = try makeTestDirectory().appendingPathComponent("cursor-agent")
        try "#!/bin/sh\nexit 0\n".write(to: supplied, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: supplied.path)
        let process = try spawn(supplied.path)
        var status: Int32 = 0
        XCTAssertEqual(waitpid(process.pid, &status, 0), process.pid)
        XCTAssertEqual(status, 0)
    }

    private func spawn(_ command: String) throws -> SpawnedProcess {
        try ProcessLauncher.spawn(command: command, arguments: [], environment: [:], workingDirectory: nil)
    }
}
