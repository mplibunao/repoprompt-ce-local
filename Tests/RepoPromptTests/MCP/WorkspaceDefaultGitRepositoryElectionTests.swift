import Foundation
import MCP
@testable import RepoPromptApp
import XCTest

@MainActor
final class WorkspaceDefaultGitRepositoryElectionTests: XCTestCase {
    private typealias Election = WorkspaceDefaultGitRepositoryElection

    /// What a call sees of a workspace that lists `declared` and has loaded `loaded`. The calling tab reads the folder
    /// of each of `worktrees` in place of its root.
    private func discovery(
        declared: [String], loaded: [URL], worktrees: [(root: URL, folder: URL)] = [], service: VCSService = VCSService()
    ) async -> MCPRepositoryDiscovery {
        let id = UUID()
        let root = { (folder: URL) in WorkspaceRootRef(id: id, name: folder.lastPathComponent, fullPath: folder.path) }
        let projection = WorkspaceRootBindingProjection(
            sessionID: UUID(),
            boundRoots: worktrees.map { worktree in
                .init(logicalRoot: root(worktree.root), physicalRoot: root(worktree.folder), binding: .init(
                    id: worktree.root.path, repositoryID: "repository", repoKey: "key", logicalRootPath: worktree.root.path,
                    worktreeID: worktree.folder.path, worktreeRootPath: worktree.folder.path, source: "test"
                ))
            },
            visibleLogicalRoots: loaded.map(root)
        )
        let unboundRoots = loaded.map(root).filter { !projection.logicalRootPaths.contains($0.standardizedFullPath) }
        return await MCPRepositoryDiscovery(
            declaredRepoPaths: declared,
            lookupContext: worktrees.isEmpty
                ? .visibleWorkspace : WorkspaceLookupContext(rootScope: projection.lookupRootScope, bindingProjection: projection),
            loadedRoots: unboundRoots + projection.physicalRootRefs,
            bindingResolver: MCPWorktreeBindingResolver(vcsService: service, gitTargetResolver: .init())
        )
    }

    /// The folder of the default repository.
    private func defaultRepository(
        declared: [String], loaded: [URL], worktree: (root: URL, folder: URL)? = nil, service: VCSService
    ) async throws -> String {
        let discovery = await discovery(declared: declared, loaded: loaded, worktrees: worktree.map { [$0] } ?? [], service: service)
        return try Election.elect(in: discovery).repo.rootPath
    }

    private func assertRefused(
        _ expected: MCPError, _ label: String, _ elect: () async throws -> String
    ) async {
        do {
            let path = try await elect()
            XCTFail("\(label): used \(path)")
        } catch {
            XCTAssertEqual(error as? MCPError, expected, label)
        }
    }

    func testAnUnusableFirstRootIsRefusedAndNoOtherRootReplacesIt() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "DefaultRepository")
        let first = try fixture.makeRepository(named: "first", files: ["a.txt": "a"])
        let second = try fixture.makeRepository(named: "second", files: ["b.txt": "b"])
        let plain = fixture.sandbox.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: false)
        let link = fixture.sandbox.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        let service = VCSService()

        let throughLink = try await defaultRepository(declared: [link.path, second.path], loaded: [second, first], service: service)
        XCTAssertEqual(throughLink, first.path)

        let rows: [(label: String, declared: [URL], loaded: [URL], failure: MCPError)] = [
            ("not loaded", [first, second], [second], Election.Refusal.firstRootNotLoaded(root: "first")),
            (
                "not in a repository",
                [plain, second, first],
                [first, second, plain],
                Election.Refusal.firstRootOutsideRepository(root: "plain", rootsWithRepository: ["second", "first"])
            ),
            ("no repository at all", [plain], [plain], Election.Refusal.firstRootOutsideRepository(root: "plain", rootsWithRepository: [])),
            ("no folders", [], [], Election.Refusal.noRoots)
        ]
        for row in rows {
            await assertRefused(row.failure, row.label) {
                try await defaultRepository(declared: row.declared.map(\.path), loaded: row.loaded, service: service)
            }
        }
    }

    /// Without its Git link, a worktree is for Git a folder of the repository around it.
    func testAWorktreeWithoutItsGitLinkIsRefusedAndTheRepositoryAroundItDoesNotReplaceIt() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "DefaultRepository")
        let main = try fixture.makeRepository(named: "main", files: ["Sources/a.txt": "a"])
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        let sources = main.appendingPathComponent("Sources")
        let rows: [(label: String, root: URL, folder: URL)] = [
            ("in the main checkout", main, main.appendingPathComponent("worktrees/linked")),
            ("in another repository, with the root's name", main, other.appendingPathComponent("main")),
            ("in another repository, at the root's place", sources, other.appendingPathComponent("Sources"))
        ]
        for (label, root, folder) in rows {
            try fixture.runGit(["worktree", "add", "--detach", folder.path], at: main)
            let usedBefore = VCSService()
            func elect(_ service: VCSService) async throws -> String {
                try await defaultRepository(declared: [root.path], loaded: [root], worktree: (root, folder), service: service)
            }
            let intact = try await elect(usedBefore)
            XCTAssertEqual(intact, folder.path, label)
            let subfolder = try await defaultRepository(
                declared: [sources.path], loaded: [sources], worktree: (sources, folder.appendingPathComponent("Sources")), service: usedBefore
            )
            XCTAssertEqual(subfolder, folder.path, "\(label), its subfolder")

            try FileManager.default.removeItem(at: folder.appendingPathComponent(".git"))

            let refusal = Election.Refusal.worktreeLostItsCheckout(root: root.lastPathComponent)
            await assertRefused(refusal, "\(label), known as a checkout from before") { try await elect(usedBefore) }
            await assertRefused(refusal, "\(label), looked up again") { try await elect(VCSService()) }
        }
    }

    /// Two roots have the name `app`. One of them shares its worktree with the root `other`.
    func testANameMeansTheFirstRootThatTheWorkspaceListsWithIt() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "DefaultRepository")
        let repository = try fixture.makeRepository(named: "repository", files: ["a/app/a": "", "m/app/b": "", "z/other/c": ""])
        let worktree = try fixture.makeRepository(named: "worktree@main", files: ["d": ""])
        let shared = repository.appendingPathComponent("a/app")
        let sibling = repository.appendingPathComponent("m/app")
        let other = repository.appendingPathComponent("z/other")
        let rows: [(declared: [URL], root: URL, token: String, names: [String])] = [
            ([other, sibling, shared], sibling, "app@main", ["other", "app"]),
            ([shared, sibling, other], shared, worktree.path + "@main", ["app", "app"])
        ]
        for row in rows {
            let discovery = await discovery(
                declared: row.declared.map(\.path), loaded: [sibling, other, shared], worktrees: [(other, worktree), (shared, worktree)]
            )
            XCTAssertEqual(discovery.lookupRoots.map(\.fullPath), [worktree.path, sibling.path])
            XCTAssertEqual(discovery.lookupRoots.map(\.name), row.names)
            XCTAssertEqual(discovery.logicalRoots(forRootRepositories: discovery.rootRepositories).map(\.fullPath), row.declared.map(\.path))
            let named = discovery.repoRootToken("app@main")
            XCTAssertEqual(named.roots.map(\.fullPath), [row.root.path])
            XCTAssertEqual(named.token, row.token)
            XCTAssertEqual(GitRepoTargetResolver.repositoryPrefix(of: discovery.repoRootToken(shared.path).token), worktree.path)
        }
    }

    /// A worktree is loaded as a root of its own, and its subfolder replaces the root `Sources` of the main checkout.
    func testAPathInsideTwoRootsMeansTheRootWhoseFolderItIs() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "DefaultRepository")
        let main = try fixture.makeRepository(named: "main", files: ["Sources/a.txt": "a", "b.txt": "b"])
        let linked = fixture.sandbox.appendingPathComponent("linked")
        try fixture.runGit(["worktree", "add", "--detach", linked.path], at: main)
        let sources = main.appendingPathComponent("Sources")
        let folder = linked.appendingPathComponent("Sources")
        let discovery = await discovery(
            declared: [linked.path, sources.path], loaded: [linked, sources], worktrees: [(sources, folder)]
        )
        for (path, root) in [(folder.path, sources), (linked.path + "/b.txt", linked)] {
            XCTAssertEqual(discovery.repoRootToken(path).roots.map(\.fullPath), [root.path], path)
        }
        let insideReplacedRoot = await self.discovery(
            declared: [linked.path, sources.path], loaded: [linked, sources],
            worktrees: [(linked, fixture.sandbox.appendingPathComponent("elsewhere")), (sources, folder)]
        )
        XCTAssertEqual(insideReplacedRoot.repoRootToken(folder.path + "@main").token, folder.path + "@main")
    }
}
