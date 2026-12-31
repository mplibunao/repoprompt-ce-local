import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Two windows show the same tab of a workspace. Each has a file view of its own, which has to follow the
    /// other window's saves. Otherwise the next snapshot stores the older files again.
    @MainActor
    final class TabFilesInTwoWindowsTests: XCTestCase {
        /// Loading several files doesn't keep their stored order. That isn't a change, so a window must not save it
        /// over files that the other window adds. A part of a file is one.
        func testShowingFilesInAnotherOrderIsNoChange() async throws {
            let stage = try await makeStage(selecting: 8)
            try await typeAndSave(in: stage.second, tab: stage.tabs[0], of: stage)
            XCTAssertEqual(stage.storedTab(stage.tabs[0], in: stage.second)?.selection.selectedPaths, stage.files)

            let files = stage.second.workspaceFilesViewModel
            let path = try XCTUnwrap(files.selectedFiles.first).fullPath
            let part = [LineRange(start: 2, end: 3)]
            _ = try await files.setSelectionSlices(entries: [.init(path: path, ranges: part)], mode: .set)
            try await waitUntil("the tab to store the part of a file") {
                stage.storedTab(stage.tabs[0], in: stage.second)?.selection.slices == [path: part]
            }
        }

        /// A file that is deselected and selected again moves to the end of the list. That's no change of this window.
        func testAFileSelectedAgainDoesNotUndoAFileFromTheOtherWindow() async throws {
            let stage = try await makeStage(selecting: 2)
            let added = Array(stage.files.prefix(3))
            let file = try XCTUnwrap(stage.second.workspaceFilesViewModel.selectedFiles.first { $0.fullPath == added[0] })
            for (isSelected, paths) in [(false, [added[1]]), (true, [added[1], added[0]])] {
                file.setIsChecked(isSelected)
                try await waitUntil("the tab to store \(paths)") {
                    stage.storedTab(stage.tabs[0], in: stage.second)?.selection.selectedPaths == paths
                }
            }
            try await select(added, in: stage.first, of: stage)
            try await save(stage.first)
            try await waitUntil("the second window to take the third file in") {
                Set(stage.storedTab(stage.tabs[0], in: stage.second)?.selection.selectedPaths ?? []) == Set(added)
            }
        }

        func testATabClosedInOneWindowLeavesTheNextTabItsFilesInTheOther() async throws {
            let stage = try await makeStage()
            _ = await stage.first.promptManager.closeComposeTab(stage.tabs[0].id)
            try await save(stage.first)
            try await waitUntil("the second window to show the next tab's files") {
                shownFiles(in: stage.second) == [stage.files[1]]
            }
            XCTAssertEqual(stage.second.promptManager.currentComposeTabs.map(\.id), [stage.tabs[1].id])
            try await typeAndSave(in: stage.second, tab: stage.tabs[1], of: stage)
            try await assertFiles([stage.files[1]], ofTab: stage.tabs[1], in: stage)
        }

        func testTheSidebarFollowsAnotherWindowsTabsWithoutReloadingTheTabInFront() async throws {
            let stage = try await makeStage()
            let (first, second) = (stage.first.promptManager, stage.second.promptManager)
            let manager = stage.second.workspaceManager
            let front = stage.tabs[0]
            try await typeAndSave(in: stage.second, tab: front, of: stage)
            let text = second.promptText
            try await waitUntil("the first window to receive the edit") {
                stage.storedTab(front, in: stage.first)?.promptText == text
            }
            var loads = 0
            manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { _ in loads += 1 }
            defer { manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil) }

            let created = await first.createBackgroundComposeTab(strategy: .blank, name: "Draft")
            let tab = try XCTUnwrap(created)
            func checkTabInFront() {
                XCTAssertEqual(second.activeComposeTabID, front.id)
                XCTAssertEqual(second.promptText, text)
                XCTAssertEqual(shownFiles(in: stage.second), [stage.files[0]])
                XCTAssertEqual(loads, 0)
            }
            func checkSidebar(_ name: String?) async throws {
                try await save(stage.first)
                try await waitUntil("the second window to accept the change to the background tab") {
                    stage.storedTab(tab, in: stage.second)?.name == name
                }
                let snapshot = try XCTUnwrap(second.sidebarWorkspaceSnapshot)
                let rows = stage.second.agentModeViewModel.agentChatsSidebarSessions(for: snapshot.composeTabs)
                XCTAssertEqual(snapshot.workspaceID, stage.workspaceID)
                XCTAssertEqual(rows.first { $0.tabID == tab.id }?.title, name, "sidebar row")
                XCTAssertEqual(second.currentComposeTabs.first { $0.id == tab.id }?.name, name, "open tab")
                checkTabInFront()
            }

            try await checkSidebar("Draft")
            XCTAssertTrue(first.renameComposeTab(tab.id, to: "Notes"))
            try await checkSidebar("Notes")
            _ = await first.closeComposeTab(tab.id)
            try await checkSidebar(nil)

            // By default, the sidebar only lists tabs that are linked to an Agent chat.
            let (background, chatID) = (stage.tabs[1], UUID())
            XCTAssertTrue(stage.first.workspaceManager.compareAndSetActiveAgentSessionID(
                expected: nil, replacement: chatID, forTabID: background.id, inWorkspaceID: stage.workspaceID
            ))
            try await save(stage.first)
            try await waitUntil("the second window to accept the link to the chat") {
                stage.storedTab(background, in: stage.second)?.activeAgentSessionID == chatID
            }
            let published = try XCTUnwrap(second.sidebarWorkspaceSnapshot).composeTabs
            let linkedRows = stage.second.agentModeViewModel.sidebarSessions(for: published)
            XCTAssertEqual(linkedRows.first { $0.tabID == background.id }?.sessionID, chatID, "linked sidebar row")
            checkTabInFront()
        }

        func testDeletingAnArchivedTabInOneWindowUpdatesTheOtherWindowsArchive() async throws {
            let stage = try await makeStage()
            let (first, second) = (stage.first.promptManager, stage.second.promptManager)
            _ = await first.stashTab(stage.tabs[1].id)
            try await save(stage.first)
            let archive = try XCTUnwrap(first.currentStashedTabs.first)
            try await waitUntil("the archived tab in the second window") {
                second.sidebarWorkspaceSnapshot?.stashedTabs.map(\.id) == [archive.id]
            }

            _ = await first.deleteStashedTab(archive.id)
            try await save(stage.first)
            try await waitUntil("the second window to accept the deletion") {
                stage.second.workspaceManager.activeWorkspace?.stashedTabs.isEmpty == true
            }
            XCTAssertEqual(second.sidebarWorkspaceSnapshot?.stashedTabs, [], "sidebar archive")
            XCTAssertEqual(second.currentStashedTabs, [])
        }

        func testFilesChangedInOneWindowAreShownInTheOtherUnlessItChangedThemToo() async throws {
            for changesBoth in [false, true] {
                let stage = try await makeStage()
                if changesBoth {
                    try await select([stage.files[2]], in: stage.second, of: stage)
                }
                try await select([stage.files[1]], in: stage.first, of: stage)
                XCTAssertTrue(stage.first.promptManager.renameComposeTab(stage.tabs[0].id, to: "Renamed"))
                try await save(stage.first)
                try await waitUntil("the second window to take the save in, both changed: \(changesBoth)") {
                    stage.storedTab(stage.tabs[0], in: stage.second)?.name == "Renamed"
                }
                let expected = [stage.files[changesBoth ? 2 : 1]]
                try await waitUntil("the second window to show \(expected), both changed: \(changesBoth)") {
                    shownFiles(in: stage.second) == expected
                }
                try await typeAndSave(in: stage.second, tab: stage.tabs[0], of: stage)
                try await assertFiles(expected, ofTab: stage.tabs[0], in: stage)
            }
        }

        /// An agent's selection reaches both windows, but not the lines that are saved for the tab, so those are older.
        /// After an edit, the app saves the older lines of the edited file again, and both windows hear about it.
        func testAnEditOfOneFileKeepsTheSelectedLinesOfAnotherInBothWindows() async throws {
            let stage = try await makeStage()
            let paths = Array(stage.files.prefix(2))
            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspaceID, tabID: stage.tabs[0].id)
            let scope = PartitionScope(workspaceID: identity.workspaceID, tabID: identity.tabID)
            let line = [LineRange(start: 1, end: 1)]
            let (files, store) = (stage.first.workspaceFilesViewModel, stage.first.workspaceFileContextStore)
            // The app follows lines through an edit only if it has the old text and saved the lines with that text's date.
            // Nothing in the app loads the text here today, so the test does.
            let edited = try XCTUnwrap(files.selectedFiles.first)
            let (folder, relativePath) = (edited.standardizedRootFolderPath, edited.standardizedRelativePath)
            _ = await edited.latestContent
            try await SelectionSliceCoordinator().applyPartitionUpdates(
                forRootPath: folder,
                scope: scope,
                updates: [relativePath: .init(
                    ranges: [LineRange(start: 2, end: 2)],
                    fileModificationTime: edited.modificationDate.timeIntervalSince1970
                )],
                mode: .setPaths
            )
            let selection = StoredSelection(selectedPaths: paths, slices: [paths[0]: line, paths[1]: line])
            _ = await stage.first.selectionCoordinator.persistSelection(selection, for: identity, source: .mcpTabContext)

            let roots = await store.roots()
            let root = try XCTUnwrap(roots.first { $0.standardizedFullPath == folder })
            _ = try await store.editFile(rootID: root.id, relativePath: relativePath, newContent: "first\nsecond\nthird\nfourth\n")
            try await waitUntil("the saved lines to follow the edit") {
                await files._testLoadSlicesForScope(rootPath: folder, scope: scope, relativePath: relativePath)?.anchors != nil
            }
            _ = await files.waitForPendingSliceRebasesAndCaptureFence(affectingCandidatePaths: [paths[0]])
            for (name, window) in [("second", stage.second), ("first", stage.first)] {
                try await typeAndSave(in: window, tab: stage.tabs[0], of: stage)
                XCTAssertEqual(window.workspaceFilesViewModel.snapshotSelection().slices, selection.slices, "the file view of the \(name) window")
                XCTAssertEqual(stage.storedTab(stage.tabs[0], in: window)?.selection.slices, selection.slices, "the tab in the \(name) window")
            }
            let saved = try savedWorkspace(at: stage.fileURL).composeTabs.first { $0.id == identity.tabID }
            XCTAssertEqual(saved?.selection.slices, selection.slices, "the workspace file")
        }

        func testTypingAndSelectingLoadsNothingAgainInTheSameWindow() async throws {
            let stage = try await makeStage()
            let manager = stage.first.workspaceManager
            var loads = 0
            manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { _ in loads += 1 }
            defer { manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil) }
            let mirrors = stage.first.selectionCoordinator.selectionMirrorDebugSnapshot().workersCreated
            for file in [stage.files[1], stage.files[2]] {
                try await select([file], in: stage.first, of: stage)
                try await typeAndSave(in: stage.first, tab: stage.tabs[0], of: stage)
                try await waitUntil("the second window to show \(file)") { shownFiles(in: stage.second) == [file] }
                // The second window can have something to save after it has shown the files.
                try await save(stage.second)
                try await save(stage.first)
            }
            // The first window has handled all of the second one's saves once it has this name.
            XCTAssertTrue(stage.second.promptManager.renameComposeTab(stage.tabs[0].id, to: "Renamed"))
            try await save(stage.second)
            try await waitUntil("the first window to take the name in") {
                stage.storedTab(stage.tabs[0], in: stage.first)?.name == "Renamed"
            }
            XCTAssertEqual(loads, 0)
            XCTAssertEqual(stage.first.selectionCoordinator.selectionMirrorDebugSnapshot().workersCreated, mirrors)
        }

        func testFilesAddedInTwoStepsReachTheOtherWindow() async throws {
            let stage = try await makeStage()
            for count in [6, 8] {
                let files = Array(stage.files.prefix(count))
                try await select(files, in: stage.first, of: stage)
                try await save(stage.first)
                try await waitUntil("the second window to show \(count) files") {
                    Set(shownFiles(in: stage.second)) == Set(files)
                }
                try await typeAndSave(in: stage.second, tab: stage.tabs[0], of: stage)
                try await assertFiles(files, ofTab: stage.tabs[0], in: stage)
            }
        }

        func testATabClosedElsewhereDuringACanceledWorkspaceSwitchGivesWayToTheNextOne() async throws {
            let stage = try await makeStage()
            let manager = stage.second.workspaceManager
            manager.registerSwitchSessionProvider(ConfirmationRequiringSwitchSessionProvider())
            let other = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
            let workspaceSwitch = Task { await manager.requestWorkspaceSwitch(to: other, reason: "test") }
            try await waitUntil("the question before the switch") { manager.pendingSwitchConfirmation != nil }
            _ = await stage.first.promptManager.closeComposeTab(stage.tabs[0].id)
            try await save(stage.first)
            try await waitUntil("the second window to take the save in") { stage.storedTab(stage.tabs[0], in: stage.second) == nil }
            try manager.resolveSwitchConfirmation(id: XCTUnwrap(manager.pendingSwitchConfirmation).id, allow: false)
            _ = await workspaceSwitch.value
            try await waitUntil("the second window to show the next tab's files") {
                shownFiles(in: stage.second) == [stage.files[1]]
            }
            try await typeAndSave(in: stage.second, tab: stage.tabs[1], of: stage)
            try await assertFiles([stage.files[1]], ofTab: stage.tabs[1], in: stage)
        }

        /// During a workspace switch, the file view is empty until the folders are shown. A click must not store that.
        /// Once they are, the user can change the files of the tab in front or click a tab whose files load after the switch.
        func testClickingATabWhileItsWorkspaceOpensOrClosesKeepsBothTabs() async throws {
            enum Moment {
                case closing, beforeTheFolders, afterTheFolders, afterTheFoldersAndBack, asTheSwitchEnds
            }
            for (moment, fileCount) in [
                (Moment.closing, 1), (.beforeTheFolders, 1), (.beforeTheFolders, 0), (.afterTheFolders, 1), (.afterTheFoldersAndBack, 1),
                (.asTheSwitchEnds, 1)
            ] {
                let label = "\(moment), \(fileCount) files in tab One"
                let stage = try await makeStage(selecting: fileCount)
                let (manager, prompts) = (stage.first.workspaceManager, stage.first.promptManager)
                let system = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
                let fileView = stage.first.workspaceFilesViewModel
                let store = fileView.workspaceFileContextStore
                let front = moment == .afterTheFoldersAndBack ? 0 : 1
                var expected = stage.tabs.map(\.selection.selectedPaths)
                var click: Task<Void, Never>?
                let clickTabTwo = { @MainActor in click = Task { await prompts.switchComposeTab(stage.tabs[1].id) } }
                let folderHold = WindowRestoreHold()
                let clickHold = WindowRestoreHold()
                defer {
                    Task {
                        await folderHold.open()
                        await clickHold.open()
                    }
                    manager.setWorkspaceSwitchPhaseDidChangeHandlerForTesting(nil)
                    manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                    manager.setWorkspaceFoldersDidShowHandlerForTesting(nil)
                }
                switch moment {
                case .closing:
                    // While the next workspace is read, the old one's tab is in front without its folders.
                    manager.setWorkspaceSwitchPhaseDidChangeHandlerForTesting { phase in
                        if phase == .loadingTargetWorkspace, click == nil {
                            clickTabTwo()
                        }
                    }
                case .beforeTheFolders:
                    let (workspaceID, folder) = (stage.workspaceID, stage.tabs[0].expandedFolders[0])
                    await store.setRootLoadWillStartHandler { path in
                        if path == folder {
                            await folderHold.enterAndWait(workspaceID: workspaceID)
                        }
                    }
                    // Tab One's state is in place, and its files come next. The click runs this for tab Two as well.
                    manager.setComposeTabFastStateDidApplyHandlerForTesting { tabID in
                        guard tabID == stage.tabs[0].id, click == nil else { return }
                        clickTabTwo()
                        await click?.value
                        await folderHold.open()
                    }
                case .afterTheFolders, .afterTheFoldersAndBack:
                    expected[front].append(stage.files[2])
                    manager.setWorkspaceFoldersDidShowHandlerForTesting {
                        guard click == nil, manager.activeWorkspaceID == stage.workspaceID else { return }
                        clickTabTwo()
                        await click?.value
                        if front == 0 {
                            await prompts.switchComposeTab(stage.tabs[0].id)
                        }
                        await fileView.findFiles(atPaths: [stage.files[2]]).values.first?.setIsChecked(true)
                    }
                case .asTheSwitchEnds:
                    manager.setWorkspaceFoldersDidShowHandlerForTesting {
                        guard click == nil, manager.activeWorkspaceID == stage.workspaceID else { return }
                        clickTabTwo()
                        let held = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                            await clickHold.workspaceID == stage.workspaceID
                        }
                        XCTAssertTrue(held, "tab Two came to the front before the switch ended")
                    }
                    // Let the workspace switch finish between showing tab Two and loading its files.
                    manager.setComposeTabFastStateDidApplyHandlerForTesting { tabID in
                        guard tabID == stage.tabs[1].id else { return }
                        await clickHold.enterAndWait(workspaceID: stage.workspaceID)
                    }
                }
                await startupTestAwaitBounded("closing didn't finish: \(label)", seconds: 30) {
                    try? await self.switchWindow(stage.first, to: system.id)
                }
                await startupTestAwaitBounded("opening didn't finish: \(label)", seconds: 30) {
                    try? await self.switchWindow(stage.first, to: stage.workspaceID)
                }
                await clickHold.open()
                await store.setRootLoadWillStartHandler(nil)
                let didHold = await folderHold.workspaceID != nil
                XCTAssertEqual(didHold, moment == .beforeTheFolders, "the folders waited for the click: \(label)")
                let started = try XCTUnwrap(click, label)
                await startupTestAwaitBounded("the click didn't finish: \(label)", seconds: 30) { await started.value }

                XCTAssertEqual(prompts.activeComposeTabID, stage.tabs[front].id, label)
                let isShown = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    Set(self.shownFiles(in: stage.first)) == Set(expected[front])
                }
                XCTAssertTrue(isShown, "the shown files: \(label)")
                try await typeAndSave(in: stage.first, tab: stage.tabs[front], of: stage)
                let saved = try savedWorkspace(at: stage.fileURL)
                let arrived = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    stage.storedTab(stage.tabs[front], in: stage.second)?.promptText == prompts.promptText
                }
                XCTAssertTrue(arrived, "the save in the second window: \(label)")
                for (tab, files) in zip(stage.tabs, expected) {
                    for (place, copy) in [
                        ("the first window", stage.storedTab(tab, in: stage.first)),
                        ("the file", saved.composeTabs.first { $0.id == tab.id }),
                        ("the second window", stage.storedTab(tab, in: stage.second))
                    ] {
                        XCTAssertEqual(copy.map { Set($0.selection.selectedPaths) }, Set(files), "\(tab.name) in \(place): \(label)")
                        // The app opens its own folder `_git_data` as well.
                        let closed = copy.map { Set(tab.expandedFolders).subtracting($0.expandedFolders) }
                        XCTAssertEqual(closed, [], "folders of \(tab.name) that aren't open in \(place): \(label)")
                    }
                }
            }
        }

        /// The load that follows the folders can have started with the older files. The newer ones still need theirs.
        func testFilesThatTheOtherWindowSavesWhileAWorkspaceOpensAreShown() async throws {
            let stage = try await makeStage()
            let manager = stage.first.workspaceManager
            let system = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
            try await switchWindow(stage.first, to: system.id)
            var (areFoldersShown, hasSaved, hasArrived) = (false, false, false)
            manager.setWorkspaceFoldersDidShowHandlerForTesting { areFoldersShown = true }
            manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting { tabID in
                guard areFoldersShown, !hasSaved, tabID == stage.tabs[0].id else { return }
                hasSaved = true
                try? await self.select([stage.files[2]], in: stage.second, of: stage)
                try? await self.save(stage.second)
                hasArrived = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    stage.storedTab(stage.tabs[0], in: stage.first)?.selection.selectedPaths == [stage.files[2]]
                }
            }
            defer {
                manager.setWorkspaceFoldersDidShowHandlerForTesting(nil)
                manager.setComposeTabHeavyFileStateWillApplyHandlerForTesting(nil)
            }
            await startupTestAwaitBounded("opening didn't finish", seconds: 30) {
                try? await self.switchWindow(stage.first, to: stage.workspaceID)
            }
            XCTAssertTrue(hasArrived, "the other window's save during the load after the folders")
            try await waitUntil("the other window's file") { shownFiles(in: stage.first) == [stage.files[2]] }
            try await typeAndSave(in: stage.first, tab: stage.tabs[0], of: stage)
            try await assertFiles([stage.files[2]], ofTab: stage.tabs[0], in: stage)
        }

        /// The file view still belongs to the closed tab when the load after the folders starts.
        func testATabClosedElsewhereWhileAWorkspaceOpensGivesWayToTheNextOne() async throws {
            let stage = try await makeStage()
            let manager = stage.first.workspaceManager
            let system = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))
            try await switchWindow(stage.first, to: system.id)
            var isClosed = false
            manager.setWorkspaceFoldersDidShowHandlerForTesting {
                _ = await stage.second.promptManager.closeComposeTab(stage.tabs[0].id)
                try? await self.save(stage.second)
                isClosed = await MCPWindowTestSupport.waitUntil(timeout: .seconds(5)) {
                    stage.storedTab(stage.tabs[0], in: stage.first) == nil
                }
            }
            defer { manager.setWorkspaceFoldersDidShowHandlerForTesting(nil) }
            await startupTestAwaitBounded("opening didn't finish", seconds: 30) {
                try? await self.switchWindow(stage.first, to: stage.workspaceID)
            }
            XCTAssertTrue(isClosed, "the other window's save before the load after the folders")
            try await waitUntil("the next tab's files") { shownFiles(in: stage.first) == [stage.files[1]] }
            XCTAssertEqual(stage.first.promptManager.promptText, "Second")
            try await typeAndSave(in: stage.first, tab: stage.tabs[1], of: stage)
            try await assertFiles([stage.files[1]], ofTab: stage.tabs[1], in: stage)
        }

        // MARK: - Helpers

        @MainActor
        private struct Stage {
            let first: WindowState
            let second: WindowState
            let workspaceID: UUID
            let fileURL: URL
            let tabs: [ComposeTabState]
            let files: [String]

            func storedTab(_ tab: ComposeTabState, in window: WindowState) -> ComposeTabState? {
                window.workspaceManager.composeTab(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tab.id))
            }
        }

        /// Tab One is in front in both windows, with the first files. Tab Two has the second file. Both have the folder and
        /// its subfolder `src` open, which has the second file and is only loaded together with it.
        private func makeStage(selecting count: Int = 1) async throws -> Stage {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            // A window that opens later could already start in the test's workspace.
            let windows = await [makeDomainRuntimeWindow(on: runtime), makeDomainRuntimeWindow(on: runtime)]
            let root = try makeTestDirectory(name: "TabFiles")
            let source = root.appendingPathComponent("src", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let files = (1 ... 8).map { ($0 == 2 ? source : root).appendingPathComponent("\($0).txt").path }
            for file in files {
                try "first\nsecond\nthird\n".write(toFile: file, atomically: true, encoding: .utf8)
            }
            let tabs = [
                ComposeTabState(
                    name: "One", selection: StoredSelection(selectedPaths: Array(files.prefix(count))),
                    expandedFolders: [root.path, source.path], promptText: "First"
                ),
                ComposeTabState(
                    name: "Two", selection: StoredSelection(selectedPaths: [files[1]]),
                    expandedFolders: [root.path, source.path], promptText: "Second"
                )
            ]
            let workspace = WorkspaceModel(
                name: "Shared \(UUID().uuidString)", repoPaths: [root.path], composeTabs: tabs, activeComposeTabID: tabs[0].id
            )
            let fileURL = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
            for window in windows {
                try await switchWindow(window, to: workspace.id)
                // The app links a chat to a tab when it's first shown. The second window then takes over that link.
                try await waitUntil("the shown tab's chat and files") {
                    window.workspaceManager.composeTab(with: tabs[0].id)?.activeChatSessionID != nil
                        && Set(shownFiles(in: window)) == Set(files.prefix(count))
                }
                try await save(window)
            }
            return Stage(
                first: windows[0], second: windows[1], workspaceID: workspace.id, fileURL: fileURL, tabs: tabs, files: files
            )
        }

        /// Selects files in the first tab, which is in front, and waits until the tab has them.
        private func select(_ files: [String], in window: WindowState, of stage: Stage) async throws {
            await window.workspaceFilesViewModel.selectFiles(withPaths: files)
            try await waitUntil("the tab to store \(files.count) files") {
                Set(stage.storedTab(stage.tabs[0], in: window)?.selection.selectedPaths ?? []) == Set(files)
            }
        }

        private func shownFiles(in window: WindowState) -> [String] {
            window.workspaceFilesViewModel.selectedFiles.map(\.fullPath)
        }

        /// The app stores what the file view shows together with typed text.
        private func typeAndSave(in window: WindowState, tab: ComposeTabState, of stage: Stage) async throws {
            let text = "Typed \(UUID().uuidString)"
            window.promptManager.promptText = text
            try await waitUntil("the tab to store the typed text") { stage.storedTab(tab, in: window)?.promptText == text }
            try await save(window)
        }

        private func save(_ window: WindowState) async throws {
            try await waitForACleanVersion(window.workspaceManager)
        }

        private func assertFiles(_ files: [String], ofTab tab: ComposeTabState, in stage: Stage) async throws {
            for (name, window) in [("first", stage.first), ("second", stage.second)] {
                try await waitUntil("\(files) in the \(name) window") {
                    Set(stage.storedTab(tab, in: window)?.selection.selectedPaths ?? []) == Set(files)
                        && Set(shownFiles(in: window)) == Set(files)
                }
            }
            let saved = try savedWorkspace(at: stage.fileURL).composeTabs.first { $0.id == tab.id }
            XCTAssertEqual(saved.map { Set($0.selection.selectedPaths) }, Set(files))
        }

        private func waitUntil(_ description: String, _ condition: @MainActor () async -> Bool) async throws {
            guard await MCPWindowTestSupport.waitUntil(timeout: .seconds(10), condition) else {
                throw MCPWindowTestSupport.FixtureError.readinessFailed("timed out waiting for \(description)")
            }
        }
    }
#endif
