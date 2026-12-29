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
        let snapshot = GitStatusActor.GitStatusSnapshot(
            rootPath: "",
            gitRootPath: (fixture.targetA.file.fullPath as NSString).deletingLastPathComponent,
            isGitRepo: true,
            backendKind: nil,
            unstagedFiles: changedFiles.map {
                VCSUncommittedFile(path: $0.relativePath, status: "M")
            },
            currentBranch: "main",
            availableBranches: [],
            availableRemoteBranches: [],
            availableTags: [],
            gitWorktreeContext: nil,
            contextReadNumber: 0,
            totalAdditions: 0,
            totalDeletions: 0,
            commitDelta: nil,
            errorMessage: nil,
            trigger: .explicitRefresh,
            generation: generation
        )
        await gitViewModel.test_applyStatusSnapshot(snapshot)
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
            return .init(
                rootPath: root.fullPath,
                isGitRepo: true,
                backendKind: .git,
                gitWorktreeContext: context,
                contextReadNumber: 0
            )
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
            await activity.run()
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base, activity.name)
            finishOlderRefresh([], true)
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
        finish([], false)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testOlderDetectionsKeepTheBranchOfALaterSwitch() async throws {
        let fixture = try ReviewGitRepositoryFixture(name: "BranchSwitch")
        let repository = try fixture.makeRepository(named: "main", files: ["a.txt": "a"])
        try fixture.runGit(["branch", "switched"], at: repository)
        let statusActor = GitStatusActor(vcsService: VCSService())
        let model = GitViewModel(statusActor: statusActor)
        let root = makeRoot("main", path: repository.path)
        model.updateRootFolders([root])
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
        with detections: [GitStatusActor.RepoDetection] = []
    ) throws {
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        finish(detections, true)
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
