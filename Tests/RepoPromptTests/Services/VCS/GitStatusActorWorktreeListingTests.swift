import Foundation
@testable import RepoPromptApp
import XCTest

final class GitStatusActorWorktreeListingTests: XCTestCase {
    private let listings = CodemapLockedValues<String>()
    private let commandFolders = CodemapLockedValues<String?>()

    func testRefreshListsOncePerRepositoryAndLabelsEachFolder() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["Sources/a.txt": "a"])
        let first = try addWorktree("first", at: "first", of: main, in: fixture)
        let second = try addWorktree("second", at: "second", of: main, in: fixture)
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        try fixture.runGit(["checkout", "-b", "other-branch"], at: other)
        let subfolder = main.appendingPathComponent("Sources")

        let branches = await refreshedBranches(GitStatusActor(vcsService: makeVCSService()), [second, main, other, subfolder, first])

        XCTAssertEqual(branches, ["second", "main", "other-branch", "main", "first"])
        XCTAssertEqual(listings.values.count, 2)
    }

    func testBranchStatusAndGitDirectoryFollowTheReplacementCheckout() async throws {
        for keepsOldRecord in [true, false] {
            let label = keepsOldRecord ? "old record kept" : "old record removed"
            let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
            let main = try fixture.makeRepository(named: "main", files: ["old.txt": "old"])
            let checkout = try addWorktree("linked", at: "checkout", of: main, in: fixture)
            let service = makeVCSService()
            let oldBranch = try await service.getCurrentBranch(at: checkout)
            XCTAssertEqual(oldBranch, "linked", label)
            let oldLayout = await service.gitRepositoryLayout(forRepoRoot: checkout)
            XCTAssertEqual(oldLayout?.commonDir.path, main.appendingPathComponent(".git").path, label)

            if keepsOldRecord {
                try FileManager.default.removeItem(at: checkout)
            } else {
                try fixture.runGit(["worktree", "remove", checkout.path], at: main)
            }
            _ = try fixture.makeRepository(named: "checkout", files: ["new.txt": "new"])
            try fixture.runGit(["branch", "next"], at: checkout)
            try fixture.write("changed", to: "new.txt", at: checkout)

            let branch = try? await service.getCurrentBranch(at: checkout)
            XCTAssertEqual(branch, "main", label)
            let status = try? await service.getWorkingStatus(at: checkout)
            XCTAssertEqual(status, VCSWorkingStatus(staged: [], modified: ["new.txt"], untracked: []), label)
            let layout = await service.gitRepositoryLayout(forRepoRoot: checkout)
            XCTAssertEqual(layout?.gitDir.path, checkout.appendingPathComponent(".git").path, label)

            let result = try? await service.switchGitBranch(GitBranchSwitchRequest(branchName: "next"), at: checkout)
            XCTAssertEqual(try fixture.runGit(["branch", "--show-current"], at: checkout), "next\n", label)
            XCTAssertEqual(result?.newHead, try fixture.runGit(["rev-parse", "HEAD"], at: checkout).trimmingCharacters(in: .newlines), label)
        }
    }

    func testFoldersThatAreNoLongerCheckoutsAreSkippedAndRequestsForThemAreRefused() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        try fixture.runGit(["checkout", "-b", "other-branch"], at: other)
        let deleted = try addWorktree("deleted", at: "z-deleted", of: main, in: fixture)
        let removed = try addWorktree("removed", at: "other/removed", of: main, in: fixture)
        let unregistered = try addWorktree("unregistered", at: "main/unregistered", of: main, in: fixture)
        let linked = try addWorktree("linked", at: "z-linked", of: main, in: fixture)
        let folders = [deleted, main, removed, unregistered, linked, other]
        let service = makeVCSService()
        let statusActor = GitStatusActor(vcsService: service)
        let initialBranches = await refreshedBranches(statusActor, folders)
        XCTAssertEqual(initialBranches, ["deleted", "main", "removed", "unregistered", "linked", "other-branch"])
        XCTAssertEqual(Set(listings.values), [main.path, other.path])

        try FileManager.default.removeItem(at: deleted)
        try fixture.runGit(["worktree", "remove", removed.path], at: main)
        let newSubfolder = removed.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: newSubfolder, withIntermediateDirectories: true)
        // This folder stays on disk, but the repository has no record of it.
        try FileManager.default.removeItem(at: main.appendingPathComponent(".git/worktrees/unregistered"))

        let branches = await refreshedBranches(statusActor, folders)
        XCTAssertEqual(branches, [nil, "main", nil, nil, "linked", "other-branch"])
        XCTAssertEqual(Set(listings.values), [main.path, other.path, unregistered.path])

        // The repository still has a record of this folder, so Git itself would accept the old Git directory.
        try FileManager.default.createDirectory(at: deleted, withIntermediateDirectories: false)
        let commandsBefore = commandFolders.values.count(where: { $0 == deleted.path })
        let deletedStatus = try? await service.gitBackend().getWorkingStatus(at: deleted)
        XCTAssertNil(deletedStatus)
        XCTAssertEqual(commandFolders.values.count(where: { $0 == deleted.path }), commandsBefore)

        for folder in [removed, newSubfolder] {
            let refusesList = await isRefused { _ = try await service.listGitWorktrees(at: folder) }
            XCTAssertTrue(refusesList, folder.path)
            let refusesStatus = await isRefused { _ = try await service.getWorkingStatus(at: folder) }
            XCTAssertTrue(refusesStatus, folder.path)
        }
        let backendStatus = try? await service.gitBackend().getWorkingStatus(at: removed)
        XCTAssertNil(backendStatus)
        await statusActor.setSelectedRoot(removed.path)
        let snapshot = await statusActor.getLatestSnapshot()
        XCTAssertEqual(snapshot?.rootPath, removed.path)
        XCTAssertEqual(snapshot?.isGitRepo, false)

        try fixture.write("changed", to: "a.txt", at: linked)
        let liveSubfolder = linked.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: liveSubfolder, withIntermediateDirectories: false)
        let worktrees = try await service.listGitWorktrees(at: liveSubfolder)
        XCTAssertTrue(worktrees.contains { $0.branch == "linked" })
        let liveStatus = try await service.getWorkingStatus(at: liveSubfolder)
        XCTAssertEqual(liveStatus.modified.count, 1)
    }

    func testRequestByNameForAFolderThatIsNoLongerACheckoutIsRefused() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let named = try addWorktree("linked", at: "feature", of: main, in: fixture)
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        _ = try addWorktree("feature", at: "z-other", of: other, in: fixture)
        let plain = try addWorktree("plain", at: "z-plain", of: other, in: fixture)
        let service = makeVCSService()
        let resolver = GitRepoTargetResolver(dependencies: .init(
            resolveRepo: { url in await service.resolveRepo(from: url).map { GitRepoDescriptor(rootURL: $0.rootURL) } },
            listWorktrees: { try await service.listGitWorktrees(at: $0.rootURL) }
        ))
        let roots = [named, other].map { WorkspaceRootRef(id: UUID(), name: $0.lastPathComponent, fullPath: $0.path) }
        func select(_ token: String) async throws -> String {
            var repositories: [GitRepoDescriptor] = []
            for root in roots {
                if let resolved = await service.resolveRepo(from: URL(fileURLWithPath: root.fullPath)) {
                    repositories.append(GitRepoDescriptor(rootURL: resolved.rootURL))
                }
            }
            return try await resolver.resolveRepoRootToken(
                token, allRepos: repositories, visibleRoots: roots, defaultRepo: repositories[0]
            ).rootPath
        }
        let selectedCheckout = try await select("feature")
        XCTAssertEqual(selectedCheckout, named.path)

        try fixture.runGit(["worktree", "remove", named.path], at: main)
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: false)

        for token in ["feature", "@current"] {
            let selected = try await select(token)
            XCTAssertEqual(selected, named.path, token)
        }
        let refusesList = await isRefused { _ = try await service.listGitWorktrees(at: named) }
        XCTAssertTrue(refusesList)
        let selectedByBranch = try await select("plain")
        XCTAssertEqual(selectedByBranch, plain.path)
    }

    func testDiffRequestForAFolderThatIsNoLongerACheckoutIsRefused() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        let removed = try addWorktree("removed", at: "other/removed", of: main, in: fixture)
        let service = makeVCSService()
        let statusActor = GitStatusActor(vcsService: service, diffEngine: GitDiffEngine(vcsService: service))
        _ = await statusActor.updateRoots([main.path, removed.path])
        try fixture.write("changed", to: "a.txt", at: removed)
        try fixture.write("changed", to: "b.txt", at: other)
        await statusActor.setSelectedRoot(removed.path)
        let diff = await statusActor.generateDiff(rootPath: removed.path, inclusionMode: .all, selectedAbsolutePaths: [])
        XCTAssertEqual(diff?.contains("a.txt"), true)

        try fixture.runGit(["worktree", "remove", "--force", removed.path], at: main)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: false)
        let commandsBefore = commandFolders.values.count(where: { $0 == removed.path })

        let laterDiff = await statusActor.generateDiff(rootPath: removed.path, inclusionMode: .all, selectedAbsolutePaths: [])
        XCTAssertNil(laterDiff)
        XCTAssertEqual(commandFolders.values.count(where: { $0 == removed.path }), commandsBefore)
        let backendStatus = try? await service.gitBackend().getWorkingStatus(at: removed)
        XCTAssertNil(backendStatus)
    }

    func testCheckThatFinishesLateKeepsTheBranchOfALaterSwitch() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        try fixture.runGit(["branch", "switched"], at: main)
        // The repository has no record of this folder, so the folder needs its own listing.
        let unregistered = try addWorktree("unregistered", at: "z-unregistered", of: main, in: fixture)
        try FileManager.default.removeItem(at: main.appendingPathComponent(".git/worktrees/z-unregistered"))
        let gate = fixture.sandbox.appendingPathComponent("gate")
        defer { try? FileManager.default.removeItem(at: gate) }
        let statusActor = GitStatusActor(vcsService: makeVCSService(holding: unregistered, whileExists: gate))
        let folders = [main.path, unregistered.path]
        _ = await statusActor.updateRoots(folders)
        await statusActor.setInclusionMode(.all)
        await statusActor.setSelectedRoot(main.path)

        try Data().write(to: gate)
        let checks = CodemapLockedValues<[String?]>()
        Task { await checks.append(statusActor.updateRoots(folders).map { $0.gitWorktreeContext?.branch }) }
        // The main checkout has listed once the second listing of the other folder starts.
        try await waitUntil { self.listings.values.count(where: { $0 == unregistered.path }) == 2 }
        _ = try await statusActor.switchGitBranch(GitBranchSwitchRequest(branchName: "switched"), forRootPath: main.path)
        XCTAssertEqual(checks.values, [])
        try FileManager.default.removeItem(at: gate)
        try await waitUntil { !checks.values.isEmpty }

        XCTAssertEqual(checks.values, [["switched", nil]])
        let polled = await statusActor.refresh(trigger: .backgroundPoll)
        XCTAssertEqual(polled?.gitWorktreeContext?.branch, "switched")
        await statusActor.setInclusionMode(.none)
    }

    func testStatusPollListsNothingAndExplicitRefreshShowsANewBranch() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let statusActor = GitStatusActor(vcsService: makeVCSService())
        _ = await refreshedBranches(statusActor, [main])
        await statusActor.setInclusionMode(.all)
        await statusActor.setSelectedRoot(main.path)
        try fixture.runGit(["checkout", "-b", "switched"], at: main)
        let listingsBeforePoll = listings.values.count

        let polled = await statusActor.refresh(trigger: .backgroundPoll)
        XCTAssertEqual(polled?.currentBranch, "switched")
        XCTAssertEqual(polled?.gitWorktreeContext?.branch, "main")
        XCTAssertEqual(listings.values.count, listingsBeforePoll)

        let refreshed = await statusActor.refresh(trigger: .explicitRefresh)
        XCTAssertEqual(refreshed?.gitWorktreeContext?.branch, "switched")
        XCTAssertEqual(listings.values.count, listingsBeforePoll + 1)
        await statusActor.setInclusionMode(.none)
    }

    /// Records the folder of every Git command and of every `git worktree list`. A listing in `heldFolder`
    /// waits while `gate` exists. The wait ends after about a minute, so a failed test leaves no process behind.
    private func makeVCSService(holding heldFolder: URL? = nil, whileExists gate: URL? = nil) -> VCSService {
        let script = "n=0; while [ -e \"$0\" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n+1)); done; exec \"$@\""
        let service = GitService(processSpawner: { [listings, commandFolders] executable, arguments, environment, folder in
            commandFolders.append(folder)
            guard arguments.contains("worktree"), arguments.contains("list") else {
                return try GitService.defaultProcessSpawner(executable, arguments, environment, folder)
            }
            listings.append(folder)
            guard let gate, folder == heldFolder?.path else {
                return try GitService.defaultProcessSpawner(executable, arguments, environment, folder)
            }
            let held = ["-c", script, gate.path, executable] + arguments
            return try GitService.defaultProcessSpawner("/bin/sh", held, environment, folder)
        })
        return VCSService(gitBackend: GitBackend(gitService: service))
    }

    private func isRefused(_ request: () async throws -> Void) async -> Bool {
        do {
            try await request()
            return false
        } catch VCSError.notARepository {
            return true
        } catch {
            return false
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw XCTestError(.timeoutWhileWaiting) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func refreshedBranches(_ statusActor: GitStatusActor, _ folders: [URL]) async -> [String?] {
        await statusActor.updateRoots(folders.map(\.path)).map { $0.gitWorktreeContext?.branch }
    }

    private func addWorktree(
        _ branch: String,
        at path: String,
        of repository: URL,
        in fixture: ReviewGitRepositoryFixture
    ) throws -> URL {
        let folder = fixture.sandbox.appendingPathComponent(path)
        try fixture.runGit(["worktree", "add", "-b", branch, folder.path], at: repository)
        return folder
    }
}
