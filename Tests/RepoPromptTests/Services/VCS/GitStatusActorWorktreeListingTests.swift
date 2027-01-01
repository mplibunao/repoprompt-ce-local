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
        let statusActor = GitStatusActor(vcsService: makeVCSService(holdingSecondListingIn: unregistered, whileExists: gate))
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

    func testStatusReadThatFinishesLateKeepsTheStatusAfterALaterSwitch() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        try fixture.runGit(["branch", "switched"], at: main)
        let gate = fixture.sandbox.appendingPathComponent("gate")
        defer { try? FileManager.default.removeItem(at: gate) }
        let statusActor = GitStatusActor(vcsService: makeVCSService(holdingSecondListingIn: main, whileExists: gate))
        _ = await statusActor.updateRoots([main.path])

        try Data().write(to: gate)
        let finishedReads = CodemapLockedValues<String>()
        Task {
            await statusActor.setSelectedRoot(main.path)
            finishedReads.append("selection")
        }
        try await waitUntil { self.listings.values.count(where: { $0 == main.path }) == 2 }
        _ = try await statusActor.switchGitBranch(GitBranchSwitchRequest(branchName: "switched"), forRootPath: main.path)
        XCTAssertEqual(finishedReads.values, [])
        let statusAfterSwitch = await statusActor.getLatestSnapshot()
        XCTAssertEqual(statusAfterSwitch?.currentBranch, "switched")
        try FileManager.default.removeItem(at: gate)
        try await waitUntil { !finishedReads.values.isEmpty }

        let finalStatus = await statusActor.getLatestSnapshot()
        XCTAssertEqual(finalStatus?.currentBranch, "switched")
        XCTAssertEqual(finalStatus?.generation, statusAfterSwitch?.generation)
    }

    func testRepeatChecksOfPlainAndRemovedFoldersRunNoGitCommands() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let plain = fixture.sandbox.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: false)
        let repository = try fixture.makeRepository(named: "repository", files: ["a.txt": "a"])
        let folders = [plain.path, repository.path]
        let statusActor = GitStatusActor(vcsService: makeVCSService())
        _ = await statusActor.updateRoots(folders)
        XCTAssertEqual(commandFolders.values.count(where: { $0 == plain.path }), 1)

        let unchanged = await statusActor.updateRoots(folders)
        XCTAssertEqual(unchanged.map(\.isGitRepo), [false, true])
        XCTAssertEqual(commandFolders.values.count(where: { $0 == plain.path }), 1)

        try FileManager.default.removeItem(at: repository.appendingPathComponent(".git"))
        let commandsBefore = commandFolders.values.count
        let removed = await statusActor.updateRoots(folders)
        XCTAssertEqual(removed.map(\.isGitRepo), [false, false])
        XCTAssertEqual(removed.map { $0.gitWorktreeContext?.branch }, [nil, nil])
        let enabledFolders = await statusActor.gitEnabledRootPaths()
        XCTAssertEqual(enabledFolders, [])
        XCTAssertEqual(commandFolders.values.count, commandsBefore)
    }

    func testLateRootCheckCannotRestoreRemovedCheckout() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let removed = try addWorktree("removed", at: "a-removed", of: main, in: fixture)
        // The repository has no record of this folder, so the folder needs its own listing after the shared one.
        let unregistered = try addWorktree("unregistered", at: "z-unregistered", of: main, in: fixture)
        try FileManager.default.removeItem(at: main.appendingPathComponent(".git/worktrees/z-unregistered"))
        let gate = fixture.sandbox.appendingPathComponent("gate")
        defer { try? FileManager.default.removeItem(at: gate) }
        let statusActor = GitStatusActor(
            vcsService: makeVCSService(holdingSecondListingIn: unregistered, whileExists: gate)
        )
        let folders = [removed.path, main.path, unregistered.path]
        let beforeRemoval = await statusActor.updateRoots(folders)
        XCTAssertEqual(beforeRemoval.map(\.isGitRepo), [true, true, true])

        try Data().write(to: gate)
        let lateBranches = CodemapLockedValues<[String?]>()
        Task { await lateBranches.append(statusActor.updateRoots(folders).map { $0.gitWorktreeContext?.branch }) }
        try await waitUntil { self.listings.values.count(where: { $0 == unregistered.path }) == 2 }
        try FileManager.default.removeItem(at: removed.appendingPathComponent(".git"))
        let afterRemoval = await statusActor.updateRoots(folders)
        XCTAssertEqual(afterRemoval.map(\.isGitRepo), [false, true, true])
        XCTAssertEqual(lateBranches.values, [])
        try FileManager.default.removeItem(at: gate)
        try await waitUntil { !lateBranches.values.isEmpty }

        XCTAssertEqual(lateBranches.values, [[]])
        let enabledFolders = await statusActor.gitEnabledRootPaths()
        XCTAssertEqual(enabledFolders, [main.path, unregistered.path])
    }

    func testCheckReadsTheStatusAgainWhenTheLastReadWasOfAnotherCheckout() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let folder = try fixture.makeRepository(named: "folder", files: ["a.txt": "a"])
        let other = try fixture.makeRepository(named: "other", files: ["b.txt": "b"])
        try fixture.runGit(["checkout", "-b", "other-branch"], at: other)
        let gitDirectory = folder.appendingPathComponent(".git")
        let savedGitDirectory = fixture.sandbox.appendingPathComponent("saved.git")
        let statusActor = GitStatusActor(vcsService: makeVCSService())
        _ = await statusActor.updateRoots([folder.path])
        await statusActor.setSelectedRoot(folder.path)

        try FileManager.default.moveItem(at: gitDirectory, to: savedGitDirectory)
        try FileManager.default.moveItem(at: other.appendingPathComponent(".git"), to: gitDirectory)
        let statusOfOther = await statusActor.refresh(trigger: .explicitRefresh)
        XCTAssertEqual(statusOfOther?.currentBranch, "other-branch")
        try FileManager.default.removeItem(at: gitDirectory)
        try FileManager.default.moveItem(at: savedGitDirectory, to: gitDirectory)
        _ = await statusActor.updateRoots([folder.path])

        let status = await statusActor.getLatestSnapshot()
        XCTAssertEqual(status?.currentBranch, "main")
        XCTAssertEqual(status?.unstagedFiles.map(\.path), [])
    }

    func testLateSelectionCannotReplaceTheCurrentFolder() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let older = try fixture.makeRepository(named: "older", files: ["older.txt": "a"])
        let newer = try fixture.makeRepository(named: "newer", files: ["newer.txt": "a"])
        let statusActor = GitStatusActor(vcsService: makeVCSService())
        _ = await statusActor.updateRoots([older.path, newer.path])
        await statusActor.setSelectedRoot(newer.path, changeNumber: 1)
        try fixture.write("changed", to: "newer.txt", at: newer)

        // The user selected the older folder and went back, but the second selection arrives first.
        await statusActor.setSelectedRoot(newer.path, changeNumber: 3)
        await statusActor.setSelectedRoot(older.path, changeNumber: 2)

        let snapshot = await statusActor.getLatestSnapshot()
        XCTAssertEqual(snapshot?.rootPath, newer.path)
        XCTAssertEqual(snapshot?.unstagedFiles.map(\.path), ["newer.txt"])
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

    func testShutdownWaitsForAnExplicitRefreshAndDiscardsItsResult() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "WorktreeListing")
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let gate = fixture.sandbox.appendingPathComponent("gate")
        defer { try? FileManager.default.removeItem(at: gate) }
        let admission = GitProcessAdmissionController(globalLimit: 8, perRepositoryLimit: 8)
        let statusActor = GitStatusActor(
            vcsService: makeVCSService(holdingSecondListingIn: main, whileExists: gate, admission: admission)
        )
        // With the folder already selected, the check lists once and reads the status without another listing.
        await statusActor.setSelectedRoot(main.path)
        _ = await statusActor.updateRoots([main.path])
        let statusBefore = await statusActor.getLatestSnapshot()
        XCTAssertEqual(statusBefore?.currentBranch, "main")

        try Data().write(to: gate)
        let refresh = Task { await statusActor.refresh(trigger: .explicitRefresh) }
        try await waitUntil { self.listings.values.count == 2 }
        let waitingCallers = CodemapLockedValues<Void>()
        await statusActor.test_setRefreshDrainStarted { waitingCallers.append(()) }
        let commandsRunningAtReturn = CodemapLockedValues<Int>()
        let callers = (0 ..< 2).map { _ in
            Task {
                await statusActor.shutdown()
                await commandsRunningAtReturn.append(admission.snapshot().activeGlobal)
            }
        }
        try await waitUntil { waitingCallers.values.count + commandsRunningAtReturn.values.count == 2 }
        callers[0].cancel()
        try FileManager.default.removeItem(at: gate)
        let lateStatus = await refresh.value
        for caller in callers {
            await caller.value
        }

        XCTAssertEqual(commandsRunningAtReturn.values, [0, 0])
        XCTAssertNil(lateStatus)
        let statusAfter = await statusActor.getLatestSnapshot()
        XCTAssertEqual(statusAfter?.generation, statusBefore?.generation)
    }

    /// Records the folder of every Git command and of every `git worktree list`. The second listing in `heldFolder`
    /// waits while `gate` exists. The wait ends after about a minute, so a failed test leaves no process behind.
    private func makeVCSService(
        holdingSecondListingIn heldFolder: URL? = nil,
        whileExists gate: URL? = nil,
        admission: GitProcessAdmissionController = .shared
    ) -> VCSService {
        let script = "n=0; while [ -e \"$0\" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n+1)); done; exec \"$@\""
        let service = GitService(processAdmissionController: admission, processSpawner: { [listings, commandFolders] executable, arguments, environment, folder in
            commandFolders.append(folder)
            guard arguments.contains("worktree"), arguments.contains("list") else {
                return try GitService.defaultProcessSpawner(executable, arguments, environment, folder)
            }
            listings.append(folder)
            guard let gate, folder == heldFolder?.path, listings.values.count(where: { $0 == folder }) == 2 else {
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
