import Foundation
@testable import RepoPromptApp
import XCTest

final class OpenCodeACPLaunchResolverTests: XCTestCase {
    func testMakeLaunchConfigurationResolvesExplicitPathWithoutPriorProbe() throws {
        let directory = try makeTemporaryDirectory()
        let executable = try makeExecutable(in: directory)
        let resolver = OpenCodeACPLaunchResolver()
        let provider = OpenCodeACPAgentProvider(
            config: OpenCodeAgentConfig(
                commandName: executable.path,
                additionalPathHints: [],
                includeRepoPromptMCPServer: false,
                includeManagedConfigOverlay: false
            ),
            launchResolver: resolver
        )

        let launch = try provider.makeLaunchConfiguration(for: makeRunRequest(workspacePath: directory.path))

        XCTAssertEqual(launch.command, try canonicalExecutablePath(executable))
        XCTAssertEqual(launch.arguments, ["acp"])
        XCTAssertEqual(launch.expectedExecutableIdentity?.canonicalPath, launch.command)
    }

    func testManagedLaunchKeepsDirectMCPConfigInOverlay() throws {
        let workspace = try makeTemporaryDirectory()
        let openCode = try makeExecutable(in: workspace)
        let mcpCommand = try makeExecutable(in: makeTemporaryDirectory(), output: "RepoPrompt MCP")
        let mcpConfiguration = RepoPromptMCPServerConfiguration(command: mcpCommand.path, args: ["--backend", "app"])

        for toolProfile in [OpenCodeAgentConfig.ToolProfile.agentMode, .headless] {
            let provider = OpenCodeACPAgentProvider(
                config: OpenCodeAgentConfig(
                    commandName: openCode.path,
                    additionalPathHints: [],
                    cleanupLegacyPersistentConfig: false,
                    toolProfile: toolProfile
                ),
                repoPromptMCPConfiguration: mcpConfiguration
            )

            let launch = try provider.makeLaunchConfiguration(for: makeRunRequest(workspacePath: workspace.path))
            let overlayJSON = try XCTUnwrap(launch.environment["OPENCODE_CONFIG_CONTENT"], "\(toolProfile)")
            let overlay = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(overlayJSON.utf8)) as? [String: Any],
                "\(toolProfile)"
            )
            let mcpEntries = try XCTUnwrap(overlay["mcp"] as? [String: Any], "\(toolProfile)")
            let repoPromptEntry = try XCTUnwrap(
                mcpEntries[RepoPromptMCPServerConfiguration.defaultServerName] as? [String: Any],
                "\(toolProfile)"
            )
            let codemode = try XCTUnwrap(repoPromptEntry["codemode"] as? NSNumber, "\(toolProfile): codemode missing")
            XCTAssertEqual(CFGetTypeID(codemode), CFBooleanGetTypeID(), "\(toolProfile): codemode must be a JSON Boolean")
            XCTAssertFalse(codemode.boolValue, "\(toolProfile)")

            for resumeSessionID in [nil, "existing-session"] {
                let session = try provider.makeSessionConfiguration(
                    for: makeRunRequest(workspacePath: workspace.path, resumeSessionID: resumeSessionID),
                    mcpServer: mcpConfiguration
                )
                XCTAssertEqual(
                    session.mcpServers,
                    [],
                    "\(toolProfile) \(session.mode): an ACP-provided server would replace the overlay entry"
                )
            }
        }
    }

    func testDefaultProfileResolvesOpenCodeFromProviderSpecificHomeBin() async throws {
        let fakeHome = try makeTemporaryDirectory()
        let minimalPath = try makeTemporaryDirectory()
        let openCodeBin = fakeHome.appendingPathComponent(".opencode/bin", isDirectory: true)
        let nativeFallbackBin = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: openCodeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nativeFallbackBin, withIntermediateDirectories: true)
        let executable = try makeExecutable(in: openCodeBin)
        _ = try makeExecutable(in: nativeFallbackBin, output: "Native fallback OpenCode ACP support")
        let environment = [
            "HOME": fakeHome.path,
            "PATH": minimalPath.path,
            "SHELL": "/bin/false"
        ]
        let resolver = OpenCodeACPLaunchResolver(environmentProvider: { _ in environment })
        let config = OpenCodeAgentConfig(
            includeRepoPromptMCPServer: false,
            includeManagedConfigOverlay: false
        )

        let support = try await resolver.probeSupport(for: config)
        let launch = try resolver.resolvedLaunch(for: config)

        XCTAssertEqual(support, .supported)
        XCTAssertEqual(launch.command, try canonicalExecutablePath(executable))
    }

    func testUnsupportedBareCommandReportsCheckedCandidatesAndReasons() async throws {
        let fakeHome = try makeTemporaryDirectory()
        let pathDirectory = try makeTemporaryDirectory()
        let hintDirectory = try makeTemporaryDirectory()
        let nonExecutable = hintDirectory.appendingPathComponent("opencode")
        try "not executable\n".write(to: nonExecutable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecutable.path)
        let environment = [
            "HOME": fakeHome.path,
            "PATH": pathDirectory.path,
            "SHELL": "/bin/false"
        ]
        let resolver = OpenCodeACPLaunchResolver(launchEnvironmentProvider: { _ in
            ACPLaunchEnvironment(environment: environment, shellEnvironmentSource: .enrichedFallback)
        })
        let config = OpenCodeAgentConfig(
            commandName: "opencode",
            additionalPathHints: [hintDirectory.path],
            includeRepoPromptMCPServer: false,
            includeManagedConfigOverlay: false
        )

        let support = try await resolver.probeSupport(for: config)

        guard case let .unsupported(reason) = support else {
            return XCTFail("Expected unsupported result with diagnostic reason")
        }
        XCTAssertTrue(reason.contains("Tried:"), reason)
        XCTAssertTrue(reason.contains(hintDirectory.appendingPathComponent("opencode").path), reason)
        XCTAssertTrue(reason.contains("not executable"), reason)
        XCTAssertTrue(reason.contains(pathDirectory.appendingPathComponent("opencode").path), reason)
        XCTAssertTrue(reason.contains("missing"), reason)
        XCTAssertTrue(reason.contains("fallback PATH"), reason)
        XCTAssertTrue(reason.contains("PATH may not match Terminal"), reason)
    }

    func testOpenCodeHomeBinHintDoesNotLeakIntoNativeDefaultsOrOtherProviders() {
        let openCodeHomeBin = "~/.opencode/bin"

        XCTAssertEqual(CLILaunchProfiles.openCodeProviderSpecificPaths, [openCodeHomeBin])
        XCTAssertEqual(CLILaunchProfiles.openCode.supplementalSearchPaths.first, openCodeHomeBin)
        XCTAssertFalse(CLINativePathDefaults.defaultAdditionalPaths.contains(openCodeHomeBin))
        XCTAssertFalse(CLILaunchProfiles.claudeCode.supplementalSearchPaths.contains(openCodeHomeBin))
        XCTAssertFalse(CLILaunchProfiles.codex.supplementalSearchPaths.contains(openCodeHomeBin))
        XCTAssertFalse(CLILaunchProfiles.cursor.supplementalSearchPaths.contains(openCodeHomeBin))
    }

    func testRepeatedProbeRefreshesCurrentEnvironmentBeforeSpawn() async throws {
        let firstDirectory = try makeTemporaryDirectory()
        let secondDirectory = try makeTemporaryDirectory()
        let firstExecutable = try makeExecutable(in: firstDirectory)
        let secondExecutable = try makeExecutable(in: secondDirectory)
        let environmentBox = OpenCodeTestEnvironmentBox(environment: [
            "PATH": firstDirectory.path,
            "SHELL": "/bin/false"
        ])
        let resolver = OpenCodeACPLaunchResolver(environmentProvider: { _ in
            await environmentBox.current()
        })
        let config = OpenCodeAgentConfig(commandName: "opencode", additionalPathHints: [])

        let firstSupport = try await resolver.probeSupport(for: config)
        let firstLaunch = try resolver.resolvedLaunch(for: config)
        XCTAssertEqual(firstSupport, .supported)
        XCTAssertEqual(firstLaunch.command, try canonicalExecutablePath(firstExecutable))

        await environmentBox.set([
            "PATH": secondDirectory.path,
            "SHELL": "/bin/false"
        ])
        let secondSupport = try await resolver.probeSupport(for: config)
        let secondLaunch = try resolver.resolvedLaunch(for: config)
        XCTAssertEqual(secondSupport, .supported)
        XCTAssertEqual(secondLaunch.command, try canonicalExecutablePath(secondExecutable))
    }

    func testBareCommandWithoutSuccessfulPreflightFailsClosed() {
        let resolver = OpenCodeACPLaunchResolver(environmentProvider: { _ in [:] })

        XCTAssertThrowsError(
            try resolver.resolvedLaunch(
                for: OpenCodeAgentConfig(commandName: "opencode", additionalPathHints: [])
            )
        ) { error in
            guard case OpenCodeACPLaunchResolutionError.environmentDiscoveryRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testWorldWritableExecutableDirectoryIsRejectedWithoutExecution() async throws {
        let directory = try makeTemporaryDirectory()
        let marker = directory.appendingPathComponent("probe-ran")
        let executable = try makeExecutable(in: directory, marker: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)

        let support = try await OpenCodeACPLaunchResolver().probeSupport(
            for: OpenCodeAgentConfig(commandName: executable.path, additionalPathHints: [])
        )

        guard case .unsupported = support else {
            return XCTFail("Expected unsafe launch path to be unsupported")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testOnlyHomebrewInstallFoldersMayBeWritableByTheAdminGroup() {
        let cask = "/opt/homebrew/Caskroom/tool/1.0/bin/tool"
        let formula = "/usr/local/Cellar/tool/1.0/bin/tool"
        let user: uid_t = 501
        let admin: gid_t = 80
        let cases: [(label: String, executable: String, folder: String, mode: mode_t, owner: uid_t, group: gid_t, trusted: Bool)] = [
            ("Caskroom", cask, "/opt/homebrew/Caskroom", 0o775, user, admin, true),
            ("prefix above Caskroom", cask, "/opt/homebrew", 0o775, user, admin, true),
            ("folder of the cask", cask, "/opt/homebrew/Caskroom/tool/1.0", 0o775, 0, admin, true),
            ("Cellar on Intel", formula, "/usr/local/Cellar", 0o775, user, admin, true),
            ("world-writable", cask, "/opt/homebrew/Caskroom", 0o777, user, admin, false),
            ("owned by another user", cask, "/opt/homebrew/Caskroom", 0o775, 502, admin, false),
            ("writable by another group", cask, "/opt/homebrew/Caskroom", 0o775, user, 20, false),
            ("executable outside the install folders", "/opt/homebrew/bin/tool", "/opt/homebrew", 0o775, user, admin, false),
            ("folder with a similar name", "/opt/homebrew/Caskrooms/tool", "/opt/homebrew/Caskrooms", 0o775, user, admin, false),
            ("outside Homebrew", "/Users/Shared/Caskroom/tool", "/Users/Shared/Caskroom", 0o775, user, admin, false)
        ]

        for testCase in cases {
            XCTAssertEqual(
                ExecutableFileIdentity.permitsAdminGroupWritableDirectory(
                    canonicalPath: testCase.executable,
                    directoryPath: testCase.folder,
                    mode: testCase.mode,
                    ownerUID: testCase.owner,
                    groupGID: testCase.group,
                    effectiveUID: user
                ),
                testCase.trusted,
                testCase.label
            )
        }
    }

    func testAnACLEntryIsSeenAlthoughTheModeBitsStayTheSame() throws {
        let directory = try makeTemporaryDirectory()
        XCTAssertTrue(ExecutableFileIdentity.directoryHasNoExtendedACL(atPath: directory.path))

        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "user:nobody allow add_file,delete_child", directory.path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)

        XCTAssertFalse(ExecutableFileIdentity.directoryHasNoExtendedACL(atPath: directory.path))
    }

    func testCachedIdentityDriftFailsBeforeSpawn() async throws {
        let directory = try makeTemporaryDirectory()
        let executable = try makeExecutable(in: directory)
        let resolver = OpenCodeACPLaunchResolver()
        let config = OpenCodeAgentConfig(commandName: executable.path, additionalPathHints: [])

        let support = try await resolver.probeSupport(for: config)
        XCTAssertEqual(support, .supported)
        try FileManager.default.removeItem(at: executable)
        _ = try makeExecutable(in: directory, output: "replacement OpenCode ACP")

        XCTAssertThrowsError(try resolver.resolvedLaunch(for: config)) { error in
            guard case ExecutableFileIdentityError.identityChanged = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func makeRunRequest(workspacePath: String, resumeSessionID: String? = nil) -> ACPRunRequest {
        ACPRunRequest(
            agentKind: .openCode,
            modelString: nil,
            workspacePath: workspacePath,
            resumeSessionID: resumeSessionID,
            attachments: [],
            taskLabelKind: nil
        )
    }

    private func canonicalExecutablePath(_ url: URL) throws -> String {
        try XCTUnwrap(FileSystemService.realpathString(url.path))
    }

    private func makeTemporaryDirectory() throws -> URL {
        try makeTestDirectory(name: "OpenCodeACPLaunchResolverTests")
    }

    @discardableResult
    private func makeExecutable(
        in directory: URL,
        marker: URL? = nil,
        output: String = "OpenCode ACP support",
        exitStatus: Int32 = 0
    ) throws -> URL {
        let executable = directory.appendingPathComponent("opencode")
        var lines = ["#!/bin/sh"]
        if let marker {
            lines.append("printf '%s' \"$0\" > '\(marker.path)'")
        }
        lines.append("printf '%s\\n' '\(output)'")
        lines.append("exit \(exitStatus)")
        try lines.joined(separator: "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable
    }
}

private actor OpenCodeTestEnvironmentBox {
    private var environment: [String: String]

    init(environment: [String: String]) {
        self.environment = environment
    }

    func current() -> [String: String] {
        environment
    }

    func set(_ environment: [String: String]) {
        self.environment = environment
    }
}
