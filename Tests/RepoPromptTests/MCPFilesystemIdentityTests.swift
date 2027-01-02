@_spi(TestSupport) import RepoPromptShared
import XCTest

final class MCPFilesystemIdentityTests: XCTestCase {
    override func tearDown() {
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
        super.tearDown()
    }

    func testXCTestWithoutExplicitSandboxUsesProcessTemporaryRoot() {
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
        XCTAssertTrue(
            MCPFilesystemIdentity.test_isRunningUnderXCTest,
            "A live suite must recognize its own XCTest runtime, or it resolves the developer's real profile"
        )
        var baseEnvironment = ProcessInfo.processInfo.environment
        baseEnvironment.removeValue(forKey: "REPOPROMPT_TEST_SANDBOX_ROOT")

        let temporaryRoot = FileManager.default.temporaryDirectory.standardizedFileURL
        let realProfileRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RepoPrompt CE", isDirectory: true)
            .standardizedFileURL
        for explicitValue in [nil, "  \n"] as [String?] {
            var environment = baseEnvironment
            environment["REPOPROMPT_TEST_SANDBOX_ROOT"] = explicitValue
            let resolved = MCPFilesystemIdentity.repoPromptCE(.debug).test_applicationSupportRootURL(
                environment: environment
            ).standardizedFileURL
            let processSandboxRoot = resolved.deletingLastPathComponent().deletingLastPathComponent()

            XCTAssertTrue(
                resolved.path.hasPrefix(temporaryRoot.path + "/"),
                "Resolved \(resolved.path) outside the process temporary root"
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: processSandboxRoot.path))
            XCTAssertFalse(resolved.path == realProfileRoot.path)
            XCTAssertFalse(resolved.path.hasPrefix(realProfileRoot.path + "/"))
        }
    }

    func testNonXCTestProcessIgnoresExportedSandboxOverride() {
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
        let exportedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPFilesystemIdentityTests-exported-\(UUID().uuidString)", isDirectory: true)
        let environment = ["REPOPROMPT_TEST_SANDBOX_ROOT": exportedRoot.path]

        let resolved = MCPFilesystemIdentity.repoPromptCE(.debug).test_applicationSupportRootURL(
            environment: environment,
            isXCTestProcess: false
        )
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RepoPrompt CE Debug", isDirectory: true)

        XCTAssertEqual(resolved.standardizedFileURL, expected.standardizedFileURL)
        XCTAssertFalse(resolved.path.hasPrefix(exportedRoot.path + "/"))
    }

    func testExplicitSandboxOverrideWinsDuringXCTest() {
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
        let explicitRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPFilesystemIdentityTests-explicit-\(UUID().uuidString)", isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["REPOPROMPT_TEST_SANDBOX_ROOT"] = "  \(explicitRoot.path)\n"

        let resolved = MCPFilesystemIdentity.repoPromptCE(.debug).test_applicationSupportRootURL(
            environment: environment
        )
        let expected = explicitRoot
            .appendingPathComponent("profile", isDirectory: true)
            .appendingPathComponent("RepoPrompt CE Debug", isDirectory: true)

        XCTAssertEqual(resolved.standardizedFileURL, expected.standardizedFileURL)
    }

    /// The headless server reads the app's switches from the preferences that this identifier names, so it has to be
    /// the identifier that packaging writes into the app.
    func testTheAppsBundleIdentifierIsThePackagedOne() throws {
        let versionFile = try RepoRoot.url().appendingPathComponent("version.env")
        let packaged = try String(contentsOf: versionFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("BUNDLE_ID=") }
            .map { $0.dropFirst("BUNDLE_ID=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
        XCTAssertEqual(packaged.count, 1, "version.env needs exactly one BUNDLE_ID line: \(packaged)")
        let bundleID = try XCTUnwrap(packaged.first)
        XCTAssertEqual(MCPFilesystemIdentity.repoPromptCE(.release).appBundleIdentifier, bundleID)
        XCTAssertEqual(MCPFilesystemIdentity.repoPromptCE(.debug).appBundleIdentifier, bundleID + ".debug")
    }
}
