import Foundation
@testable import RepoPromptApp
import XCTest

final class WorkspaceCodemapGitCapabilityServiceTests: XCTestCase {
    func testRepositoryAboveARootDoesNotReplaceItsRemovedCheckout() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: #function)
        _ = try fixture.makeRepository(named: "outer", files: ["outer.txt": "outer"])
        let root = try fixture.makeRepository(named: "outer/inner", files: ["inner.txt": "inner"])
        let gitService = GitService()
        func preflight() async -> WorkspaceCodemapGitEligibilityPreflightResult {
            await WorkspaceCodemapGitCapabilityService.eligibilityPreflight(gitService: gitService, loadedRootURL: root)
        }
        let withCheckout = await preflight()
        XCTAssertEqual(withCheckout, .eligible)

        try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))

        // A terminal answer ends the retries that a transient one starts.
        let withoutCheckout = await preflight()
        XCTAssertEqual(withoutCheckout, .terminalUnavailable(.nonGit))
    }

    func testStoredNonGitAnswerIsCheckedAgainWhenALoadedRootGetsACheckout() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: #function)
        defer { fixture.cleanup() }
        _ = try fixture.makeRepository(named: "outer", files: ["outer.txt": "outer"])
        let root = try fixture.makeRepository(named: "outer/inner", files: ["Inner.swift": "struct Inner {}\n"])
        let probe = WorkspaceCodemapGitEligibilityProbe.production()
        // The background index would ask Git before the requests below do. They need no code map runtime.
        let store = WorkspaceFileContextStore(
            codemapRuntimeProvider: { throw CancellationError() },
            codemapGitEligibilityProbe: probe,
            codemapGraphIndexBuildLaunchPolicyForTesting: .disabled
        )
        let loaded = try await store.loadRoot(path: root.path)
        let record = await store.file(rootID: loaded.id, relativePath: "Inner.swift")
        let file = try XCTUnwrap(record)
        // Only a folder whose checkout was seen before counts as a plain folder once the checkout is gone.
        let withCheckout = await probe.resolve(URL(fileURLWithPath: loaded.standardizedFullPath, isDirectory: true))
        XCTAssertEqual(withCheckout, .eligible)

        try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))
        let removed = await store.requestCodemapArtifactWithOwnership(forFileID: file.id)
        guard case .unavailable(.gitTerminal(.nonGit)) = removed.result else {
            return XCTFail("Without a checkout: \(removed.result)")
        }

        try fixture.initializeRepository(at: root)
        // Loading a root that is still loaded keeps its stored answer. Unloading it first would drop the answer.
        let loadedAgain = try await store.loadRoot(path: root.path)
        XCTAssertEqual(loadedAgain.id, loaded.id)
        let restored = await store.requestCodemapArtifactWithOwnership(forFileID: file.id)
        if case .pending = restored.result, case .created = restored.ownership {} else {
            XCTFail("With a checkout again: \(restored.result)")
        }
        await store.unloadRoot(id: loaded.id)
    }

    func testSourceAuthorityRejectsCandidateChangedAfterPostRepositoryCapture() async throws {
        let repository = try ReviewGitRepositoryFixture(name: #function)
        let relativePath = "Sources/Feature.swift"
        let rootURL = try repository.makeRepository(
            named: "root",
            files: [relativePath: "struct BeforeCapture {}\n"]
        )
        let sourceURL = rootURL.appendingPathComponent(relativePath)
        let pathCaptures = CodemapLockedValues<Int>()
        let service = WorkspaceCodemapGitCapabilityService(
            namespaceSalt: Data(repeating: 0x6C, count: GitBlobRepositoryNamespace.saltByteCount),
            hooks: WorkspaceCodemapGitCapabilityServiceHooks(
                afterSourcePathFingerprintCapture: {
                    let shouldChangeCandidate = pathCaptures.values.count == 1
                    pathCaptures.append(1)
                    if shouldChangeCandidate {
                        try? Data("struct AfterCapture {}\n".utf8).write(to: sourceURL, options: .atomic)
                    }
                }
            )
        )
        let request = WorkspaceCodemapGitCapabilityRequest(
            rootID: UUID(),
            rootLifetimeID: UUID(),
            loadedRootURL: rootURL
        )
        guard case let .eligible(capability) = await service.resolve(root: request) else {
            return XCTFail("Expected an eligible Git Code Map capability")
        }
        addTeardownBlock {
            await service.release(rootEpoch: request.rootEpoch)
            repository.cleanup()
        }

        let authority = await service.makeSourceAuthority(
            capability: capability,
            observedRootEpoch: request.rootEpoch,
            observedRepositoryAuthority: capability.repositoryAuthority,
            candidateRepositoryRelativePath: relativePath,
            observedPathGeneration: 1,
            currentPathGeneration: 1,
            observedIngressGeneration: 1,
            currentIngressGeneration: 1
        )

        XCTAssertEqual(try String(contentsOf: sourceURL, encoding: .utf8), "struct AfterCapture {}\n")
        XCTAssertNil(authority)
    }
}
