import Combine
@testable import RepoPromptApp
import RepoPromptDomainRuntime
@_spi(TestSupport) import RepoPromptShared
import XCTest

@MainActor
final class WorkspaceRootSyncTests: XCTestCase {
    func testReorderRootFoldersNoOpDoesNotEmitRootChange() {
        let viewModel = WorkspaceFilesViewModel()
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(rootB)

        var changeCount = 0
        viewModel.onRootFoldersChanged = { changeCount += 1 }

        let didReorder = viewModel.reorderRootFolders(to: ["/tmp/A", "/tmp/B"])

        XCTAssertFalse(didReorder)
        XCTAssertEqual(changeCount, 0)
        XCTAssertEqual(viewModel.rootFolders.map(\.id), [rootA.id, rootB.id])
    }

    func testReorderRootFoldersEmitsOnceAndPinsSystemRootsAfterUsers() {
        let viewModel = WorkspaceFilesViewModel()
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")
        let rootC = makeRoot(name: "C", path: "/tmp/C")
        let systemScratch = makeRoot(name: "scratch", path: "/tmp/scratch", isSystemRoot: true)
        let gitData = makeRoot(name: "_git_data", path: "/tmp/_git_data", isSystemRoot: true)
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(rootB)
        viewModel.addRootFolder(rootC)
        viewModel.addRootFolder(gitData)
        viewModel.addRootFolder(systemScratch)

        var changeCount = 0
        viewModel.onRootFoldersChanged = { changeCount += 1 }

        let didReorder = viewModel.reorderRootFolders(to: ["/tmp/B", "/tmp/A"])

        XCTAssertTrue(didReorder)
        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(viewModel.rootFolders.map(\.id), [
            rootB.id,
            rootA.id,
            rootC.id, // user roots missing from desired order keep original relative order after desired roots
            systemScratch.id, // system roots stay after user roots
            gitData.id // _git_data pinned last among system roots
        ])
    }

    func testMovedRepoPathsMovesAdjacentRootAndDeduplicatesStandardizedPaths() {
        let moved = WorkspaceRootActions.movedRepoPaths(
            repoPaths: ["/tmp/A/../A", "/tmp/B", "/tmp/a"],
            movingRootPath: "/tmp/A",
            direction: .down
        )

        XCTAssertEqual(moved, ["/tmp/B", "/tmp/A"])
    }

    func testMovedRepoPathsUsesVisibleRootAdjacencyWhenPersistedRootsAreUnloaded() {
        let moved = WorkspaceRootActions.movedRepoPaths(
            repoPaths: ["/tmp/A", "/tmp/missing", "/tmp/B"],
            movingRootPath: "/tmp/B",
            direction: .up,
            visibleRootPaths: ["/tmp/A", "/tmp/B"]
        )

        XCTAssertEqual(moved, ["/tmp/B", "/tmp/missing", "/tmp/A"])
    }

    func testMovedRepoPathsNoOpsForMissingAndEdgeRoots() {
        let repoPaths = ["/tmp/A", "/tmp/B"]

        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/missing",
                direction: .down
            ),
            repoPaths
        )
        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/A",
                direction: .up
            ),
            repoPaths
        )
        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/B",
                direction: .down
            ),
            repoPaths
        )
    }

    func testRootShellProjectionsMirrorRootOrderAndHideSystemRootsForVisibleProjection() {
        let viewModel = WorkspaceFilesViewModel()
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")
        let gitData = makeRoot(name: "_git_data", path: "/tmp/_git_data", isSystemRoot: true)
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(gitData)
        viewModel.addRootFolder(rootB)

        XCTAssertEqual(viewModel.rootShellProjections.map(\.id), [rootA.id, gitData.id, rootB.id])
        XCTAssertEqual(viewModel.visibleRootShellProjections.map(\.id), [rootA.id, rootB.id])
        XCTAssertEqual(
            viewModel.rootShellProjections[0],
            WorkspaceRootShellProjection(
                id: rootA.id,
                name: rootA.name,
                fullPath: rootA.fullPath,
                standardizedFullPath: rootA.standardizedFullPath,
                isSystemRoot: false
            )
        )
        XCTAssertTrue(viewModel.rootShellProjections[1].isSystemRoot)
    }

    func testRootShellProjectionPublisherIgnoresUnrelatedPublishedChanges() {
        let viewModel = WorkspaceFilesViewModel()
        var changeCount = 0
        var cancellables = Set<AnyCancellable>()
        viewModel.rootShellProjectionsChangedPublisher
            .sink { changeCount += 1 }
            .store(in: &cancellables)

        viewModel.currentSortMethod = .dateNewest
        viewModel.codemapAutoEnabled = false

        XCTAssertEqual(changeCount, 0)
    }

    func testRootShellProjectionBatchPublishesOneFinalNotification() {
        let viewModel = WorkspaceFilesViewModel()
        var changeCount = 0
        var snapshots: [[UUID]] = []
        var cancellables = Set<AnyCancellable>()
        viewModel.rootShellProjectionsChangedPublisher
            .sink {
                changeCount += 1
                snapshots.append(viewModel.visibleRootShellProjections.map(\.id))
            }
            .store(in: &cancellables)
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")

        viewModel.beginRootShellProjectionChangeBatch()
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(rootB)
        XCTAssertEqual(changeCount, 0)
        _ = viewModel.reorderRootFolders(to: ["/tmp/B", "/tmp/A"])

        viewModel.endRootShellProjectionChangeBatch()

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(snapshots, [[rootB.id, rootA.id]])
    }

    func testValidatedSessionSelectorFiltersSafelyWithoutDuplicateIDTrapOrRoleLeakage() {
        let viewModel = WorkspaceFilesViewModel()
        let root = makeRoot(name: "Visible", path: "/tmp/validated-ui-root")
        let file = FileViewModel(
            file: File(
                name: "Visible.swift",
                path: "/tmp/validated-ui-root/Visible.swift",
                modificationDate: Date(timeIntervalSince1970: 1)
            ),
            rootPath: root.fullPath,
            rootIdentifier: root.id,
            rootFolderPath: root.fullPath,
            fileSystemService: nil
        )
        root.addChildrenBatch([.file(file)])
        viewModel.registerRootFolderForTesting(root)

        let firstRef = WorkspaceRootRef(id: root.id, name: "First", fullPath: root.fullPath)
        let secondRef = WorkspaceRootRef(id: root.id, name: "Second", fullPath: root.fullPath)
        let validScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [firstRef, secondRef],
            physicalRoots: []
        )
        let conflictingPathScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [
                firstRef,
                WorkspaceRootRef(id: root.id, name: "Other", fullPath: "/tmp/other-root")
            ],
            physicalRoots: []
        )
        let conflictingRoleScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [firstRef],
            physicalRoots: [firstRef]
        )

        XCTAssertEqual(viewModel.getAllFileViewModels(in: validScope).map(\.id), [file.id])
        XCTAssertTrue(viewModel.getAllFileViewModels(in: conflictingPathScope).isEmpty)
        XCTAssertTrue(viewModel.getAllFileViewModels(in: conflictingRoleScope).isEmpty)
    }

    func testDefaultWorkspaceAndWindowRootsUseInjectedCESupportRoot() {
        let profileRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceRootSyncTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("RepoPrompt CE", isDirectory: true)
        MCPFilesystemIdentity.test_setApplicationSupportRootOverride(profileRoot)
        defer {
            MCPFilesystemIdentity.test_setApplicationSupportRootOverride(nil)
            try? FileManager.default.removeItem(at: profileRoot.deletingLastPathComponent())
        }

        XCTAssertEqual(
            WorkspaceStoragePaths.defaultRoot,
            profileRoot.appendingPathComponent("Workspaces", isDirectory: true)
        )
        XCTAssertEqual(
            WindowSessionStore.sessionFileURL(),
            profileRoot.appendingPathComponent("windowSessions.json")
        )
    }

    func testWorkspaceDecodeCreatesDefaultComposeTabAndIgnoresRemovedLegacyFields() throws {
        let workspaceID = UUID()
        let payload = """
        {
          "id": "\(workspaceID.uuidString)",
          "schemaVersion": 1,
          "dateModified": 0,
          "name": "Legacy Fields",
          "repoPaths": ["/tmp/root"],
          "presets": [],
          "lastUsed": 0,
          "selectedMetaPromptIDs": [],
          "workingFilePaths": ["/tmp/root/legacy.swift"],
          "workingExpandedFolders": ["/tmp/root"],
          "contextBuilderState": { "useOverridePrompt": true, "overridePromptText": "legacy override" },
          "discoveryInstructions": "legacy instructions",
          "discoveryAgentRaw": "codexExec",
          "composeTabs": [],
          "stashedTabs": []
        }
        """

        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: Data(payload.utf8))

        XCTAssertEqual(decoded.composeTabs.count, 1)
        XCTAssertEqual(decoded.activeComposeTabID, decoded.composeTabs[0].id)
        XCTAssertEqual(decoded.composeTabs[0].selection, StoredSelection())
        XCTAssertEqual(decoded.composeTabs[0].expandedFolders, [])
        XCTAssertEqual(decoded.composeTabs[0].contextOverrides, ContextBuilderOverrides())
        XCTAssertEqual(decoded.composeTabs[0].contextBuilder.instructions, "")
        XCTAssertTrue(decoded.normalizationRequiresSave)

        let encoded = try String(data: JSONEncoder().encode(decoded), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("workingFilePaths"), encoded)
        XCTAssertFalse(encoded.contains("contextBuilderState"), encoded)
        XCTAssertFalse(encoded.contains("discoveryInstructions"), encoded)
    }

    func testLoadFolderPublishesRootShellProjectionWhenReorderIsNoOp() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptRootSyncTests")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try "hello".write(to: tempRoot.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let viewModel = WorkspaceFilesViewModel()
        let workspace = WorkspaceModel(name: "Load Folder", repoPaths: [tempRoot.path])
        var changeCount = 0
        var snapshots: [[UUID]] = []
        var cancellables = Set<AnyCancellable>()
        viewModel.rootShellProjectionsChangedPublisher
            .sink {
                changeCount += 1
                snapshots.append(viewModel.visibleRootShellProjections.map(\.id))
            }
            .store(in: &cancellables)

        try await viewModel.loadFolder(at: tempRoot, for: workspace)

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(snapshots, [viewModel.visibleRootShellProjections.map(\.id)])
        XCTAssertEqual(viewModel.visibleRootShellProjections.map(\.fullPath), [tempRoot.path])
    }

    func testWorkspaceFolderLoadConcurrencyLimitIsBounded() {
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 0), 0)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 1), 1)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 2), 2)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 4), 3)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 12), 3)
    }

    func testWorkspaceSaveMergePreservesDiskRepoPathsWhenNoLocalRootEdit() {
        var current = WorkspaceModel(name: "Workspace", repoPaths: ["/tmp/A", "/tmp/B"])
        current.dateModified = Date(timeIntervalSince1970: 10)
        var disk = current
        disk.repoPaths = ["/tmp/B", "/tmp/A", "/tmp/C"]
        disk.dateModified = Date(timeIntervalSince1970: 20)

        let result = WorkspaceManagerViewModel.workspaceForSavePreservingDiskRepoPaths(
            current: current,
            diskWorkspace: disk,
            lastSyncedRepoPaths: ["/tmp/A", "/tmp/B"],
            modificationDate: Date(timeIntervalSince1970: 30)
        )

        XCTAssertTrue(result.preservedDiskRepoPaths)
        XCTAssertEqual(result.workspace.repoPaths, disk.repoPaths)
        XCTAssertEqual(result.workspace.dateModified, Date(timeIntervalSince1970: 30))
    }

    func testWorkspaceSaveMergeKeepsLocalRepoPathsAfterLocalRootEdit() {
        var current = WorkspaceModel(name: "Workspace", repoPaths: ["/tmp/A", "/tmp/C"])
        current.dateModified = Date(timeIntervalSince1970: 10)
        var disk = current
        disk.repoPaths = ["/tmp/A", "/tmp/B"]

        let result = WorkspaceManagerViewModel.workspaceForSavePreservingDiskRepoPaths(
            current: current,
            diskWorkspace: disk,
            lastSyncedRepoPaths: ["/tmp/A"],
            modificationDate: Date(timeIntervalSince1970: 30)
        )

        XCTAssertFalse(result.preservedDiskRepoPaths)
        XCTAssertEqual(result.workspace.repoPaths, current.repoPaths)
    }

    #if DEBUG
        /// The app can stop between the commit to the journal and the write of the file.
        func testASaveKeepsTheJournalsFolders() async throws {
            for (label, inFile, inJournal) in [("a removed folder", 2, 1), ("an added folder", 1, 2)] {
                let fixture = try await makeJournalFixture(foldersInFile: inFile)
                let folders = Array(fixture.folders.prefix(inJournal))
                try await commitWorkingDocument(of: fixture.workspaceID, in: fixture.runtime) { $0.repoPaths = folders }
                guard await fixture.lists(folders) else { return XCTFail("\(label): the window doesn't list the journal's folders") }

                fixture.window.promptManager.promptText = "edited"
                _ = await fixture.window.workspaceManager.pollAndSaveStateWithOutcomeAsync()
                let saved = try savedWorkspace(at: fixture.fileURL)
                XCTAssertEqual(saved.composeTabs.map(\.promptText), ["edited", "second"], "\(label): the file")
                XCTAssertEqual(saved.repoPaths, folders, "\(label): the file")
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.repoPaths, folders, "\(label): the window")
                let journal = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
                XCTAssertEqual(journal?.document.metadata.repoPaths, folders, "\(label): the journal")
            }
        }

        /// A window that changes folders sends the others a notice. A folder list that another program wrote
        /// comes without one.
        func testANewFolderListLoadsItsFolders() async throws {
            for (label, inFile, inJournal, listArrives, noticeArrives) in [
                ("only the notice arrives", 1, 2, false, true),
                ("the list arrives before the notice", 1, 2, true, true),
                ("a list with another folder arrives without a notice", 1, 2, true, false),
                ("a list with one folder less arrives without a notice", 2, 1, true, false)
            ] {
                let fixture = try await makeJournalFixture(foldersInFile: inFile)
                let folders = Array(fixture.folders.prefix(inJournal))
                if !listArrives {
                    fixture.window.stopDomainWorkspacePresentationBridgeForTesting()
                }
                // The other window closes the tab in this window's editor too.
                try await commitWorkingDocument(of: fixture.workspaceID, in: fixture.runtime) {
                    $0.repoPaths = folders
                    $0.composeTabs.removeFirst()
                }
                if listArrives {
                    let arrives = await fixture.lists(folders)
                    XCTAssertTrue(arrives, "\(label): the projection")
                }
                if noticeArrives {
                    NotificationCenter.default.post(
                        name: .workspaceRepoPathsDidChange,
                        object: nil,
                        userInfo: ["managerID": UUID(), "workspaceID": fixture.workspaceID]
                    )
                }
                let isLoaded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    fixture.window.workspaceFilesViewModel.rootFolders.filter { !$0.isSystemRoot }.map(\.fullPath) == folders
                }
                XCTAssertTrue(isLoaded, "\(label): the loaded folders")
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.repoPaths, folders, "\(label): the window's list")
                XCTAssertEqual(fixture.window.promptManager.promptText, "second", "\(label): the editor")
            }
        }

        /// This window ignores its own notice, and its removal finds nothing to unload yet.
        func testAFolderRemovedWhileItLoadsIsUnloaded() async throws {
            for isRemovedHere in [false, true] {
                let label = isRemovedHere ? "removed in this window" : "removed elsewhere"
                let fixture = try await makeJournalFixture(foldersInFile: 1)
                let files = fixture.window.workspaceFilesViewModel
                let (kept, removed) = (fixture.folders[0], fixture.folders[1])
                let hold = WindowRestoreHold()
                defer { Task { await hold.open() } }
                await files.workspaceFileContextStore.setRootLoadWillStartHandler { path in
                    guard path == removed else { return }
                    await hold.enterAndWait(workspaceID: fixture.workspaceID)
                }
                var wasLoaded = false
                let subscription = files.$rootFolders.sink { wasLoaded = wasLoaded || $0.contains { $0.fullPath == removed } }
                defer { subscription.cancel() }

                try await commitWorkingDocument(of: fixture.workspaceID, in: fixture.runtime) { $0.repoPaths = fixture.folders }
                let isLoading = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) { await hold.workspaceID != nil }
                XCTAssertTrue(isLoading, "\(label): the second folder starts to load")
                if isRemovedHere {
                    await fixture.window.workspaceManager.removeFolder(removed)
                } else {
                    try await commitWorkingDocument(of: fixture.workspaceID, in: fixture.runtime) { $0.repoPaths = [kept] }
                }
                let arrives = await fixture.lists([kept])
                await hold.open()
                await files.workspaceFileContextStore.setRootLoadWillStartHandler(nil)

                XCTAssertTrue(arrives, "\(label): the second list")
                let isUnloaded = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    wasLoaded && files.rootFolders.filter { !$0.isSystemRoot }.map(\.fullPath) == [kept]
                }
                XCTAssertTrue(isUnloaded, "\(label): loaded \(files.rootFolders.map(\.fullPath)), the second folder was loaded: \(wasLoaded)")
            }
        }

        /// Another window can add a folder and select a file in it. The file can only be selected here once the folder
        /// is loaded.
        func testAFileInANewFolderIsSelectedOnceTheFolderIsLoaded() async throws {
            let fixture = try await makeJournalFixture(foldersInFile: 1)
            let files = fixture.window.workspaceFilesViewModel
            let file = fixture.folders[1] + "/new.txt"
            try "new".write(toFile: file, atomically: true, encoding: .utf8)
            let hold = WindowRestoreHold()
            defer { Task { await hold.open() } }
            await files.workspaceFileContextStore.setRootLoadWillStartHandler { _ in
                await hold.enterAndWait(workspaceID: fixture.workspaceID)
            }
            let mirrors = fixture.window.selectionCoordinator.selectionMirrorDebugSnapshot().workersExited
            try await commitWorkingDocument(of: fixture.workspaceID, in: fixture.runtime) {
                $0.repoPaths = fixture.folders
                $0.composeTabs[0].selection = StoredSelection(selectedPaths: [file])
            }
            let isTooEarly = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                await hold.workspaceID != nil
                    && fixture.window.selectionCoordinator.selectionMirrorDebugSnapshot().workersExited > mirrors
            }
            XCTAssertTrue(isTooEarly, "the selection is applied while the folder waits")
            XCTAssertEqual(files.selectedFiles.map(\.fullPath), [])
            await hold.open()
            await files.workspaceFileContextStore.setRootLoadWillStartHandler(nil)
            let isSelected = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                files.selectedFiles.map(\.fullPath) == [file]
            }
            XCTAssertTrue(isSelected)
        }

        /// A window on a saved workspace.
        @MainActor
        private struct JournalFixture {
            let runtime: MCPDomainRuntime
            let window: WindowState
            let workspaceID: UUID
            let fileURL: URL
            let folders: [String]

            func lists(_ folders: [String]) async -> Bool {
                await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    window.workspaceManager.workspace(withID: workspaceID)?.repoPaths == folders
                }
            }
        }

        private func makeJournalFixture(foldersInFile count: Int) async throws -> JournalFixture {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let folders = try ["A", "B"].map { try makeTestDirectory(name: $0).path }
            let workspace = WorkspaceModel(
                name: "Folders \(UUID().uuidString)",
                repoPaths: Array(folders.prefix(count)),
                composeTabs: [
                    ComposeTabState(name: "One", promptText: "first"),
                    ComposeTabState(name: "Two", promptText: "second")
                ]
            )
            let fileURL = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
            try await switchWindow(window, to: workspace.id)
            // The window soon links a new chat to the tab. Until that is saved, the tab counts as changed here.
            let hasChat = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                window.workspaceManager.activeWorkspace?.composeTabs.first?.activeChatSessionID != nil
            }
            XCTAssertTrue(hasChat, "the chat of the first tab")
            _ = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync()
            return JournalFixture(
                runtime: runtime,
                window: window,
                workspaceID: workspace.id,
                fileURL: fileURL,
                folders: folders
            )
        }
    #endif

    private func makeRoot(name: String, path: String, isSystemRoot: Bool = false) -> FolderViewModel {
        FolderViewModel(
            folder: Folder(name: name, path: path, modificationDate: Date(timeIntervalSince1970: 1)),
            rootPath: path,
            isExpanded: true,
            isSystemRoot: isSystemRoot
        )
    }
}
