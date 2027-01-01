@testable import RepoPromptApp
import XCTest

@MainActor
final class GitViewModelSelectionClearTests: XCTestCase {
    func testClearSelectedChangedFilesPreservesSelectedFileThatBecameClean() async {
        let fixture = makeFixture()
        let gitViewModel = makeGitViewModel(fixture: fixture)
        fixture.fileManager.selectPath(fixture.targetA.file.fullPath, kind: nil)
        fixture.fileManager.selectPath(fixture.targetB.file.fullPath, kind: nil)
        fixture.fileManager.selectPath(fixture.unrelated.file.fullPath, kind: nil)

        await publishStatus(
            changedFiles: [fixture.targetA],
            generation: 1,
            fixture: fixture,
            gitViewModel: gitViewModel
        )
        await publishStatus(
            changedFiles: [fixture.targetB],
            generation: 2,
            fixture: fixture,
            gitViewModel: gitViewModel
        )

        await gitViewModel.clearSelectedChangedFilesFromFileManager()

        XCTAssertEqual(
            selectedPaths(in: fixture.fileManager),
            [fixture.targetA.file.fullPath, fixture.unrelated.file.fullPath]
        )
    }

    func testEmptyGitStatusClearsTrackedSelectedChangedPaths() async {
        let fixture = makeFixture()
        let gitViewModel = makeGitViewModel(fixture: fixture)
        fixture.fileManager.selectPath(fixture.targetA.file.fullPath, kind: nil)

        await publishStatus(
            changedFiles: [fixture.targetA],
            generation: 1,
            fixture: fixture,
            gitViewModel: gitViewModel
        )
        await publishStatus(
            changedFiles: [],
            generation: 2,
            fixture: fixture,
            gitViewModel: gitViewModel
        )

        XCTAssertEqual(gitViewModel.test_trackedSelectedChangedAbsolutePaths, [])
        XCTAssertFalse(gitViewModel.hasTrackedSelectedChangedFiles)
    }

    func testHiddenPopoverCanonicalSelectionEmissionReconcilesTrackedChangedPaths() async {
        let fixture = makeFixture()
        let gitViewModel = makeGitViewModel(fixture: fixture)
        XCTAssertFalse(gitViewModel.isPopoverVisible)

        fixture.fileManager.selectPath(fixture.targetB.file.fullPath, kind: nil)
        await publishStatus(
            changedFiles: [fixture.targetB],
            generation: 1,
            fixture: fixture,
            gitViewModel: gitViewModel
        )
        XCTAssertEqual(
            gitViewModel.test_trackedSelectedChangedAbsolutePaths,
            [fixture.targetB.file.fullPath]
        )
        XCTAssertTrue(gitViewModel.hasTrackedSelectedChangedFiles)

        fixture.fileManager.deselectPath(fixture.targetB.file.fullPath, kind: nil)
        XCTAssertEqual(gitViewModel.test_trackedSelectedChangedAbsolutePaths, [])
        XCTAssertFalse(gitViewModel.hasTrackedSelectedChangedFiles)

        fixture.fileManager.selectPath(fixture.targetB.file.fullPath, kind: nil)
        XCTAssertEqual(
            gitViewModel.test_trackedSelectedChangedAbsolutePaths,
            [fixture.targetB.file.fullPath]
        )
        XCTAssertTrue(gitViewModel.hasTrackedSelectedChangedFiles)
    }

    private func makeGitViewModel(
        fixture: (
            fileManager: WorkspaceFilesViewModel,
            root: FolderViewModel,
            targetA: FixtureFile,
            targetB: FixtureFile,
            unrelated: FixtureFile
        )
    ) -> GitViewModel {
        GitViewModel(
            fileManager: fixture.fileManager,
            gitContextRefreshIntervalNanoseconds: 0
        )
    }

    private func publishStatus(
        changedFiles: [FixtureFile],
        generation: Int,
        fixture: (
            fileManager: WorkspaceFilesViewModel,
            root: FolderViewModel,
            targetA: FixtureFile,
            targetB: FixtureFile,
            unrelated: FixtureFile
        ),
        gitViewModel: GitViewModel
    ) async {
        await gitViewModel.test_applyStatusSnapshot(makeStatusSnapshot(
            gitRootPath: (fixture.targetA.file.fullPath as NSString).deletingLastPathComponent,
            files: changedFiles.map {
                VCSUncommittedFile(path: $0.relativePath, status: "M")
            },
            generation: generation
        ))
    }

    private func selectedPaths(in fileManager: WorkspaceFilesViewModel) -> Set<String> {
        Set(fileManager.selectedFiles.map(\.fullPath))
    }

    private func makeFixture() -> (
        fileManager: WorkspaceFilesViewModel,
        root: FolderViewModel,
        targetA: FixtureFile,
        targetB: FixtureFile,
        unrelated: FixtureFile
    ) {
        let rootURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("GitViewModelSelectionClearTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let date = Date(timeIntervalSince1970: 1000)
        let root = FolderViewModel(
            folder: Folder(name: "FixtureRoot", path: rootURL.path, modificationDate: date),
            rootPath: rootURL.path,
            isExpanded: true
        )

        let targetA = makeFile(name: "TargetA.swift", rootURL: rootURL, root: root, date: date)
        let targetB = makeFile(name: "TargetB.swift", rootURL: rootURL, root: root, date: date)
        let unrelated = makeFile(name: "Notes.md", rootURL: rootURL, root: root, date: date)
        root.addChildrenBatch([.file(targetA.file), .file(targetB.file), .file(unrelated.file)])

        let fileManager = WorkspaceFilesViewModel()
        fileManager.registerRootFolderForTesting(root)
        for file in [targetA.file, targetB.file, unrelated.file] {
            fileManager.selectFileForTesting(file)
            fileManager.deselectPath(file.fullPath, kind: nil)
        }
        return (fileManager, root, targetA, targetB, unrelated)
    }

    private func makeFile(
        name: String,
        rootURL: URL,
        root: FolderViewModel,
        date: Date
    ) -> FixtureFile {
        let file = FileViewModel(
            file: File(name: name, path: rootURL.appendingPathComponent(name).path, modificationDate: date),
            rootPath: rootURL.path,
            hierarchyLevel: 1,
            rootIdentifier: root.id,
            rootFolderPath: rootURL.path,
            fileSystemService: nil,
            parentFolder: root
        )
        return FixtureFile(file: file, relativePath: name)
    }

    private struct FixtureFile {
        let file: FileViewModel
        let relativePath: String
    }
}

private func makeStatusSnapshot(
    rootPath: String = "",
    gitRootPath: String?,
    files: [VCSUncommittedFile] = [],
    branch: String = "main",
    contextReadNumber: Int = 0,
    generation: Int
) -> GitStatusActor.GitStatusSnapshot {
    .init(
        rootPath: rootPath,
        gitRootPath: gitRootPath,
        isGitRepo: true,
        backendKind: nil,
        unstagedFiles: files,
        currentBranch: branch,
        availableBranches: [],
        availableRemoteBranches: [],
        availableTags: [],
        gitWorktreeContext: nil,
        contextReadNumber: contextReadNumber,
        totalAdditions: 0,
        totalDeletions: 0,
        commitDelta: nil,
        errorMessage: nil,
        trigger: .explicitRefresh,
        generation: generation
    )
}

/// A check of the model itself never has a higher number than these detections.
private func makeRepoDetection(
    rootPath: String,
    isGitRepo: Bool = false,
    gitWorktreeContext: GitWorktreeContextSummary? = nil,
    contextReadNumber: Int = 0,
    checkoutChangeNumber: Int = 0
) -> GitStatusActor.RepoDetection {
    .init(
        rootPath: rootPath,
        isGitRepo: isGitRepo,
        backendKind: isGitRepo ? .git : nil,
        gitWorktreeContext: gitWorktreeContext,
        contextReadNumber: contextReadNumber,
        checkNumber: .max,
        checkoutChangeNumber: checkoutChangeNumber
    )
}

@MainActor
final class GitViewModelPollingBackoffTests: XCTestCase {
    private let base: UInt64 = 2_500_000_000

    func testUnchangedRefreshesLengthenTheWaitAndAChangeRestoresTheBase() async throws {
        let model = GitViewModel()
        let root = makeRoot("one")
        model.updateRootFolders([root])
        func detection(branch: String) -> GitStatusActor.RepoDetection {
            let context = GitWorktreeContextSummary(
                repositoryID: "repository",
                repoKey: "repository",
                repositoryDisplayName: "one",
                worktreeID: "worktree",
                worktreePath: root.fullPath,
                worktreeName: "one",
                isMain: true,
                branch: branch,
                head: nil,
                isDetached: false
            )
            return makeRepoDetection(rootPath: root.fullPath, isGitRepo: true, gitWorktreeContext: context)
        }
        for expected in [base, 5_000_000_000, 10_000_000_000, 20_000_000_000, 30_000_000_000, 30_000_000_000] {
            try finishRefresh(of: model, with: [detection(branch: "main")])
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, expected)
        }
        try finishRefresh(of: model, with: [detection(branch: "switched")])
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testFocusedWindowStopsAtFiveSeconds() async throws {
        let model = GitViewModel()
        model.updateRootFolders([makeRoot("one")])
        model.setWindowFocused(true)
        for _ in 0 ..< 3 {
            try finishRefresh(of: model)
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, 5_000_000_000)
        }
        model.setWindowFocused(false)
        try finishRefresh(of: model)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, 10_000_000_000)
        await model.shutdownForWindowClose()
    }

    func testFocusStartsTheRefreshDuringALongWaitAndWindowCloseEndsTheNextWait() async throws {
        let refreshed = expectation(description: "refresh started")
        let model = GitViewModel(gitContextRefreshIntervalNanoseconds: 3_600_000_000_000) { _ in
            refreshed.fulfill()
            return []
        }
        model.updateRootFolders([makeRoot("one")])
        let firstWait = try await nextWait(of: model, after: nil)
        model.setWindowFocused(true)
        await fulfillment(of: [refreshed], timeout: 10)
        let secondWait = try await nextWait(of: model, after: firstWait)
        XCTAssertFalse(secondWait.isCancelled)
        model.prepareForWindowClose()
        XCTAssertTrue(secondWait.isCancelled)
    }

    func testActivityDuringARefreshKeepsTheBaseWait() async throws {
        let model = GitViewModel()
        model.updateRootFolders([makeRoot("one")])
        let activities: [(name: String, run: @MainActor () async -> Void)] = [
            ("folder list changes", { model.updateRootFolders([self.makeRoot("two")]) }),
            ("popover opens and closes", {
                model.isPopoverVisible = true
                model.isPopoverVisible = false
            }),
            ("explicit refresh", { await model.fetchUnstagedFiles(trigger: .explicitRefresh) }),
            ("window gains focus", { model.setWindowFocused(true) })
        ]
        for activity in activities {
            try finishRefresh(of: model)
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base * 2, activity.name)
            let finishOlderRefresh = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh(), activity.name)
            let detections = plainFolderDetections(of: model)
            await activity.run()
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base, activity.name)
            finishOlderRefresh(detections, true)
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base, activity.name)
        }
        await model.shutdownForWindowClose()
    }

    func testUnchangedRefreshWhilePopoverIsVisibleKeepsTheBaseWait() async throws {
        let model = GitViewModel()
        model.updateRootFolders([makeRoot("one")])
        model.isPopoverVisible = true
        try finishRefresh(of: model)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testCancelledRefreshLeavesTheWaitAloneAndRefreshesDoNotOverlap() async throws {
        let model = GitViewModel()
        model.updateRootFolders([makeRoot("one")])
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        XCTAssertNil(model.test_beginPeriodicGitContextRefresh(), "Refreshes must not overlap")
        finish(plainFolderDetections(of: model), false)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testOlderDetectionsKeepTheBranchOfALaterSwitch() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "BranchSwitch")
        let repository = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        try fixture.runGit(["branch", "switched"], at: repository)
        let statusActor = GitStatusActor(vcsService: VCSService())
        let model = makeModelWithoutPeriodicChecks(statusActor)
        let root = makeRoot("main", path: repository.path)
        model.updateRootFolders([root])
        await waitUntil { model.selectedRootFolder != nil }
        let finishOlderRefresh = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        let olderDetections = await statusActor.updateRoots([root.fullPath])
        XCTAssertEqual(olderDetections.first?.gitWorktreeContext?.branch, "main")

        _ = try await model.switchGitBranch(
            GitBranchSwitchRequest(branchName: "switched"),
            forRootPath: root.fullPath,
            standardizedRootPath: root.standardizedFullPath
        )
        finishOlderRefresh(olderDetections, true)
        let context = model.gitWorktreeContext(forStandardizedRootPath: root.standardizedFullPath)
        XCTAssertEqual(context?.branch, "switched")
        await model.shutdownForWindowClose()
    }

    func testOlderDetectionsCannotRestoreARemovedCheckout() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitPicker")
        let removed = try fixture.makeRepository(named: "removed", files: ["a.txt": "a"])
        let main = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        let statusActor = GitStatusActor(vcsService: VCSService())
        let beforeRemoval = await statusActor.updateRoots([removed.path, main.path])
        XCTAssertEqual(beforeRemoval.map(\.isGitRepo), [true, true])
        try FileManager.default.removeItem(at: removed.appendingPathComponent(".git"))

        let model = makeModelWithoutPeriodicChecks(statusActor)
        model.updateRootFolders([makeRoot("removed", path: removed.path), makeRoot("main", path: main.path)])
        await waitUntil { model.selectedRootFolder != nil }
        try finishRefresh(of: model, with: beforeRemoval)
        XCTAssertEqual(model.gitEnabledRootFolders.map(\.fullPath), [main.path])
        XCTAssertEqual(model.selectedRootFolder?.fullPath, main.path)
        await model.shutdownForWindowClose()
    }

    func testPickerFollowsCheckoutChanges() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitPicker")
        let plain = fixture.sandbox.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: false)
        let repository = try fixture.makeRepository(named: "b", files: ["b.txt": "b"])
        let statusActor = GitStatusActor(vcsService: VCSService())
        let model = makeModelWithoutPeriodicChecks(statusActor)
        XCTAssertEqual(model.gitDiffInclusionMode, .none)
        let (a, b) = (makeRoot("a", path: plain.path), makeRoot("b", path: repository.path))
        model.updateRootFolders([a, b])
        await waitUntil { model.selectedRootFolder != nil }
        XCTAssertEqual(model.gitEnabledRootFolders.map(\.name), ["b"])
        XCTAssertEqual(model.selectedRootFolder?.name, "b")

        _ = try fixture.makeRepository(named: "a", files: ["a.txt": "a"])
        try await checkFolders(of: model, with: statusActor)
        XCTAssertEqual(model.gitEnabledRootFolders.map(\.name), ["a", "b"])
        XCTAssertEqual(model.gitWorktreeContext(forStandardizedRootPath: a.standardizedFullPath)?.branch, "main")
        XCTAssertEqual(model.selectedRootFolder?.name, "b")

        model.selectedRootFolder = a
        try FileManager.default.removeItem(at: plain.appendingPathComponent(".git"))
        try await checkFolders(of: model, with: statusActor)
        XCTAssertEqual(model.gitEnabledRootFolders.map(\.name), ["b"])
        XCTAssertEqual(model.selectedRootFolder?.name, "b")

        try FileManager.default.removeItem(at: repository.appendingPathComponent(".git"))
        try await checkFolders(of: model, with: statusActor)
        XCTAssertEqual(model.gitEnabledRootFolders.map(\.name), [])
        XCTAssertEqual(model.selectedRootFolder?.name, "a")
        XCTAssertFalse(model.hasValidRepository)
        await model.shutdownForWindowClose()
    }

    func testRestoredSelectionRefreshesWithDiffsOff() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "GitPicker")
        let repository = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        try fixture.write("changed", to: "a.txt", at: repository)
        let statusActor = GitStatusActor(vcsService: VCSService())
        let model = makeModelWithoutPeriodicChecks(statusActor)
        XCTAssertEqual(model.gitDiffInclusionMode, .none)
        model.updateRootFolders([makeRoot("main", path: repository.path)])
        await waitUntil { model.currentBranch == "main" }
        XCTAssertEqual(model.unstagedFiles.map(\.path), ["a.txt"])

        let gitDirectory = repository.appendingPathComponent(".git")
        let removedGitDirectory = fixture.sandbox.appendingPathComponent("removed.git")
        try FileManager.default.moveItem(at: gitDirectory, to: removedGitDirectory)
        try await checkFolders(of: model, with: statusActor)
        await waitUntil { model.currentBranch == nil }
        XCTAssertNil(model.currentBranch)
        XCTAssertEqual(model.unstagedFiles.map(\.path), [])

        try FileManager.default.moveItem(at: removedGitDirectory, to: gitDirectory)
        try await checkFolders(of: model, with: statusActor)
        await waitUntil { model.currentBranch == "main" }
        XCTAssertEqual(model.currentBranch, "main")
        XCTAssertEqual(model.unstagedFiles.map(\.path), ["a.txt"])

        let statusReads = await statusActor.getLatestSnapshot()?.generation
        try await checkFolders(of: model, with: statusActor)
        let statusReadsAfterUnchangedCheck = await statusActor.getLatestSnapshot()?.generation
        XCTAssertEqual(statusReadsAfterUnchangedCheck, statusReads)
        await model.shutdownForWindowClose()
    }

    func testLateStatusSnapshotsAreIgnored() async throws {
        let model = GitViewModel()
        let root = makeRoot("one")
        model.updateRootFolders([root])
        try finishRefresh(of: model, with: [
            makeRepoDetection(rootPath: root.fullPath, isGitRepo: true, contextReadNumber: 5, checkoutChangeNumber: 5)
        ])
        let snapshots: [(branch: String, folder: String, contextReadNumber: Int, generation: Int, shown: String?)] = [
            ("earlier checkout", root.fullPath, 4, 10, nil),
            ("current", root.fullPath, 5, 11, "current"),
            ("earlier snapshot", root.fullPath, 5, 10, "current"),
            ("other folder", "/nonexistent/other", 5, 12, "current")
        ]
        for snapshot in snapshots {
            await model.test_applyStatusSnapshot(makeStatusSnapshot(
                rootPath: snapshot.folder,
                gitRootPath: snapshot.folder,
                branch: snapshot.branch,
                contextReadNumber: snapshot.contextReadNumber,
                generation: snapshot.generation
            ))
            XCTAssertEqual(model.currentBranch, snapshot.shown, snapshot.branch)
        }
        await model.shutdownForWindowClose()
    }

    func testWindowCloseStopsStatusPollingAndRejectsLateUpdates() async throws {
        let statusActor = GitStatusActor(vcsService: VCSService())
        let (ticks, clock) = AsyncStream.makeStream(of: Void.self)
        let waits = CodemapLockedValues<Void>()
        await statusActor.test_setPollingWait {
            waits.append(())
            for await _ in ticks {
                return
            }
        }
        let model = makeModelWithoutPeriodicChecks(statusActor)
        // Ends the poll even if closing the model doesn't.
        addTeardownBlock { await statusActor.shutdown() }
        model.gitDiffInclusionMode = .all
        await waitUntil { waits.values.count == 1 }
        let initialSnapshot = await statusActor.getLatestSnapshot()
        let initialStatus = try XCTUnwrap(initialSnapshot)
        clock.yield()
        await waitUntil { waits.values.count == 2 }
        let polledStatus = await statusActor.getLatestSnapshot()
        XCTAssertEqual(polledStatus?.generation, initialStatus.generation + 1)
        let pollingTask = await statusActor.test_pollingTask
        let poll = try XCTUnwrap(pollingTask)

        model.prepareForWindowClose()
        await model.shutdownForWindowClose()
        XCTAssertTrue(poll.isCancelled)
        XCTAssertEqual(model.test_pendingWindowCloseTaskCount, 0)

        await model.test_applyStatusSnapshot(makeStatusSnapshot(gitRootPath: nil, branch: "late", generation: .max))
        XCTAssertNil(model.currentBranch)
        clock.yield()
        await statusActor.setInclusionMode(.none)
        await statusActor.setInclusionMode(.all)
        await statusActor.setSelectedRoot("/nonexistent/late")
        await statusActor.setSelectedDiffBranch("late")
        await statusActor.restartPollingIfNeeded()
        let lateDetections = await statusActor.updateRoots(["/nonexistent/late"])
        let lateStatus = await statusActor.refresh(trigger: .explicitRefresh)
        let lateStreams = CodemapLockedValues<[Int]>()
        let subscriber = Task {
            await lateStreams.append(statusActor.statusStream.reduce(into: []) { $0.append($1.generation) })
        }
        defer { subscriber.cancel() }
        await waitUntil { !lateStreams.values.isEmpty }
        XCTAssertEqual(lateStreams.values, [[]], "A late stream ends at once without a snapshot")

        let pollAfterClose = await statusActor.test_pollingTask
        XCTAssertNil(pollAfterClose)
        XCTAssertEqual(lateDetections.map(\.rootPath), [])
        XCTAssertNil(lateStatus)
        let diffBranch = await statusActor.getSelectedDiffBranch()
        XCTAssertEqual(diffBranch, "HEAD")
        let statusAfterClose = await statusActor.getLatestSnapshot()
        XCTAssertEqual(statusAfterClose?.generation, polledStatus?.generation)
    }

    /// The model starts with Include set to none, whatever an earlier run saved.
    private func makeModelWithoutPeriodicChecks(_ statusActor: GitStatusActor) -> GitViewModel {
        let key = "gitDiffInclusionMode"
        let saved = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(GitDiffInclusionMode.none.rawValue, forKey: key)
        addTeardownBlock {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        return GitViewModel(statusActor: statusActor, gitContextRefreshIntervalNanoseconds: 3_600_000_000_000)
    }

    /// Runs the next periodic check now.
    private func checkFolders(of model: GitViewModel, with statusActor: GitStatusActor) async throws {
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        await finish(statusActor.updateRoots(model.availableRootFolders.map(\.fullPath)), true)
    }

    /// Gives up after ten seconds without a failure, so that the next assertion shows the wrong value.
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func nextWait(of model: GitViewModel, after previous: Task<Void, Never>?) async throws -> Task<Void, Never> {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.test_gitContextRefreshWaitTask == previous, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertNotEqual(model.test_gitContextRefreshWaitTask, previous, "The loop started no wait")
        return try XCTUnwrap(model.test_gitContextRefreshWaitTask)
    }

    private func finishRefresh(
        of model: GitViewModel,
        with detections: [GitStatusActor.RepoDetection]? = nil
    ) throws {
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        finish(detections ?? plainFolderDetections(of: model), true)
    }

    /// What a check finds in folders without a repository.
    private func plainFolderDetections(of model: GitViewModel) -> [GitStatusActor.RepoDetection] {
        model.availableRootFolders.map { makeRepoDetection(rootPath: $0.fullPath) }
    }

    private func makeRoot(_ name: String, path: String? = nil) -> FolderViewModel {
        // The default folder doesn't exist, so no Git repository is read.
        let path = path ?? "/nonexistent/git-polling/" + name
        return FolderViewModel(
            folder: Folder(name: name, path: path, modificationDate: .distantPast),
            rootPath: path,
            isExpanded: true
        )
    }
}
