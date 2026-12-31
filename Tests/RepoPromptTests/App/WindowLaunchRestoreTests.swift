import Combine
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Launch restore of a saved multi-window session through the shared `WindowStatesManager`.
    @MainActor
    final class WindowLaunchRestoreTests: XCTestCase {
        /// Every window a test registers through `register(_:)`, closed by the teardown that
        /// `beginLaunchRestore()` adds.
        private var registeredWindows: [WindowState] = []
        /// Every restore hold a test installs, opened by that teardown so no restore task hangs.
        private var restoreHolds: [WindowRestoreHold] = []

        override func setUp() {
            super.setUp()
            AppWindowOpener.shared.resetForTesting()
        }

        override func tearDown() {
            AppWindowOpener.shared.resetForTesting()
            super.tearDown()
        }

        func testLaunchRestoreOpensEveryRemainingEntryOneAtATime() async throws {
            let workspaces = try await makeSavedWorkspaces(count: 3)
            let savedIDs = Set(workspaces.map(\.id))
            let windowStates = try beginLaunchRestore()
            var openedHolds: [WindowRestoreHold] = []
            let opener = installOpener {
                let window = self.makeWindow()
                openedHolds.append(self.holdRestore(of: window, onlyFor: savedIDs))
                self.register(window)
            }
            let firstWindow = makeWindow()
            let firstHold = holdRestore(of: firstWindow, onlyFor: savedIDs)
            register(firstWindow)

            windowStates.finishRestoreSessionLoadForTesting(entries: workspaces.map(entry(for:)))
            let firstTarget = try await waitForHold(firstHold, "the first window's restore")
            XCTAssertEqual(firstTarget, workspaces[0].id)

            var restoringHold = firstHold
            for index in 1 ..< workspaces.count {
                XCTAssertEqual(opener.requestCount, index - 1, "windows requested while window \(index) was restoring")
                await restoringHold.open()
                try await waitUntil("the driver's window \(index + 1) to reach its restore hold") {
                    guard openedHolds.count == index else { return false }
                    return await openedHolds[index - 1].workspaceID != nil
                }
                restoringHold = openedHolds[index - 1]
                let target = await restoringHold.workspaceID
                XCTAssertEqual(target, workspaces[index].id, "window \(index + 1)'s restore target")
            }
            await restoringHold.open()
            try await waitUntil("every restore attempt to return") {
                windowStates.allWindows.allSatisfy { !$0.isWorkspaceRestoreInFlight }
            }

            XCTAssertEqual(opener.requestCount, workspaces.count - 1)
            XCTAssertEqual(
                windowStates.allWindows.map(\.workspaceManager.activeWorkspaceID),
                workspaces.map { $0.id as UUID? }
            )
        }

        func testWindowOpenedForAnotherCallerTakesNoEntry() async throws {
            let workspaces = try await makeSavedWorkspaces(count: 2)
            let windowStates = try beginLaunchRestore()
            let opener = installOpener {
                self.register(self.makeWindow())
            }
            let firstWindow = makeWindow()
            let firstHold = holdRestore(of: firstWindow, onlyFor: Set(workspaces.map(\.id)))
            register(firstWindow)
            windowStates.finishRestoreSessionLoadForTesting(entries: workspaces.map(entry(for:)))
            _ = try await waitForHold(firstHold, "the first window's restore")

            // A routed MCP request opens a window while the second saved entry is still queued.
            let callerWindow = try await windowStates.openNewMainWindow()
            XCTAssertFalse(callerWindow.isWorkspaceRestoreInFlight, "the caller's window took a saved entry")

            await firstHold.open()
            try await waitUntil("the driver to open and restore a window for the second entry") {
                windowStates.allWindows.count == 3
                    && windowStates.allWindows.allSatisfy { !$0.isWorkspaceRestoreInFlight }
            }

            XCTAssertEqual(opener.requestCount, 2, "one window for the caller and one for the second entry")
            let restoredWindows = windowStates.allWindows.filter { $0 !== callerWindow }
            XCTAssertEqual(
                restoredWindows.map(\.workspaceManager.activeWorkspaceID),
                workspaces.map { $0.id as UUID? }
            )
            let callerWorkspaceID = callerWindow.workspaceManager.activeWorkspaceID
            XCTAssertFalse(
                workspaces.contains { $0.id == callerWorkspaceID },
                "the caller's window restored a saved workspace"
            )
        }

        func testDockWindowTakesNoEntryOnceTheDriverStarts() async throws {
            let workspaces = try await makeSavedWorkspaces(count: 3)
            let savedIDs = Set(workspaces.map(\.id))
            let windowStates = try beginLaunchRestore()
            // One hold per window the opener registers, in request order.
            var openedHolds: [WindowRestoreHold] = []
            let opener = installOpener {
                let window = self.makeWindow()
                openedHolds.append(self.holdRestore(of: window, onlyFor: savedIDs))
                self.register(window)
            }
            let firstWindow = makeWindow()
            let firstHold = holdRestore(of: firstWindow, onlyFor: savedIDs)
            register(firstWindow)
            windowStates.finishRestoreSessionLoadForTesting(entries: workspaces.map(entry(for:)))
            _ = try await waitForHold(firstHold, "the first window's restore")
            await firstHold.open()
            try await waitUntil("the driver's first window to reach its restore hold") {
                guard openedHolds.count == 1 else { return false }
                return await openedHolds[0].workspaceID != nil
            }

            // Dock > New Window while the driver's window restores and the third entry is queued.
            AppWindowOpener.shared.requestMainWindowFromDock()
            let dockWindow = try XCTUnwrap(registeredWindows.last)
            XCTAssertFalse(dockWindow.isWorkspaceRestoreInFlight, "the Dock window took a saved entry")

            await openedHolds[0].open()
            try await waitUntil("the driver to open a window for the third entry") {
                guard openedHolds.count == 3 else { return false }
                return await openedHolds[2].workspaceID != nil
            }
            let thirdTarget = await openedHolds[2].workspaceID
            XCTAssertEqual(thirdTarget, workspaces[2].id)
            await openedHolds[2].open()
            try await waitUntil("every restore attempt to return") {
                windowStates.allWindows.allSatisfy { !$0.isWorkspaceRestoreInFlight }
            }

            XCTAssertEqual(opener.requestCount, 3, "two windows for saved entries and one for the Dock")
            XCTAssertEqual(windowStates.allWindows.count, workspaces.count + 1)
            let restoredWindows = windowStates.allWindows.filter { $0 !== dockWindow }
            XCTAssertEqual(
                restoredWindows.map(\.workspaceManager.activeWorkspaceID),
                workspaces.map { $0.id as UUID? }
            )
            XCTAssertFalse(
                savedIDs.contains { $0 == dockWindow.workspaceManager.activeWorkspaceID },
                "the Dock window restored a saved workspace"
            )
        }

        func testCaptureKeepsEverySavedEntryDuringRestore() async throws {
            let workspaces = try await makeSavedWorkspaces(count: 2)
            let order = [workspaces[0], workspaces[1], workspaces[0]]
            let savedIDs = order.map { $0.id as UUID? }
            let windowStates = try beginLaunchRestore()
            // Records the driver's requests without opening a window, so a capture can see a
            // request outstanding; the test then registers the window that satisfies it.
            let opener = installOpener()

            windowStates.finishRestoreSessionLoadForTesting(entries: order.map(entry(for:)))
            XCTAssertEqual(captureIDs(), savedIDs, "with entries queued before any window registered")

            for (index, workspace) in order.enumerated() {
                if index > 0 {
                    try await waitUntil("the driver to request window \(index + 1)") {
                        opener.requestCount == index
                    }
                    XCTAssertEqual(captureIDs(), savedIDs, "with the driver's request for window \(index + 1) outstanding")
                }
                let window = makeWindow()
                register(window)
                try await waitUntil("window \(index + 1)'s restore attempt to return") {
                    !window.isWorkspaceRestoreInFlight
                }
                XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
                XCTAssertEqual(captureIDs(), savedIDs, "after \(index + 1) restores returned")
            }
        }

        // MARK: - Working copy on a runtime

        func testSwitchKeepsSelectedLinesThroughATokenCountAndSave() async throws {
            try await checkSelectedLinesThroughATokenCountAndSave(restoring: false)
        }

        func testLaunchRestoreKeepsSelectedLinesThroughATokenCountAndSave() async throws {
            try await checkSelectedLinesThroughATokenCountAndSave(restoring: true)
        }

        private func checkSelectedLinesThroughATokenCountAndSave(restoring: Bool) async throws {
            let (window, workspace, fileURL) = try await openWorkspaceWithSelectedLine(restoring: restoring)
            let tab = workspace.composeTabs[0]
            func check(_ selection: StoredSelection?, _ place: String) {
                XCTAssertEqual(selection?.selectedPaths, tab.selection.selectedPaths, place)
                XCTAssertEqual(selection?.slices, tab.selection.slices, place)
            }

            check(window.workspaceFilesViewModel.snapshotSelection(), "the file view after opening")
            XCTAssertTrue(window.promptManager.resolvePromptContext().includeFiles)
            await window.promptManager.tokenCountingViewModel.forceImmediateRecount()
            check(window.workspaceManager.composeTab(with: tab.id)?.selection, "the tab after counting tokens")

            window.promptManager.promptText = "edited"
            try await waitUntil("the tab to store the edit") {
                window.workspaceManager.composeTab(with: tab.id)?.promptText == "edited"
            }
            try await waitForACleanVersion(window.workspaceManager)
            let saved = try savedWorkspace(at: fileURL).composeTabs.first { $0.id == tab.id }
            XCTAssertEqual(saved?.promptText, "edited")
            check(saved?.selection, "the workspace file after saving")
        }

        func testEditingSelectedLinesAfterASwitchWritesOnlyToTheTab() async throws {
            let (window, workspace, _) = try await openWorkspaceWithSelectedLine(restoring: false)
            let files = window.workspaceFilesViewModel
            let tab = workspace.composeTabs[0]
            let path = tab.selection.selectedPaths[0]
            let secondLine = [LineRange(start: 2, end: 2)]
            _ = try await files.setSelectionSlices(entries: [.init(path: path, ranges: secondLine)], mode: .set)

            let inTab = await files._testLoadSlicesForScope(
                rootPath: workspace.repoPaths[0], scope: PartitionScope(workspaceID: workspace.id, tabID: tab.id), relativePath: "1.txt"
            )
            let inWorkspace = await files._testLoadSlicesForScope(
                rootPath: workspace.repoPaths[0], scope: PartitionScope(workspaceID: workspace.id), relativePath: "1.txt"
            )
            XCTAssertEqual(inTab?.ranges, secondLine, "the tab's saved lines")
            XCTAssertNil(inWorkspace, "the workspace without a tab")
        }

        func testRestoreKeepsJournalOnlyEditsThroughTheNextSave() async throws {
            let storage = try makeDomainRuntimeStorage()
            let firstTab = ComposeTabState(name: "First", promptText: "first saved")
            let secondTab = ComposeTabState(name: "Second", promptText: "second saved")
            let workspace = WorkspaceModel(
                name: "Journal Restore \(UUID().uuidString)",
                repoPaths: [],
                composeTabs: [firstTab, secondTab],
                activeComposeTabID: firstTab.id
            )
            // Duplicate cleanup leaves such a hidden copy, whose tabs keep their IDs. Its name puts it
            // before the restored workspace in every list.
            let recoveryCopy = WorkspaceModel(
                name: "A Recovery Copy \(UUID().uuidString)",
                repoPaths: [],
                isHiddenInMenus: true,
                consolidatedIntoWorkspaceID: workspace.id,
                composeTabs: [ComposeTabState(id: firstTab.id, name: "First", promptText: "recovery copy")],
                activeComposeTabID: firstTab.id
            )
            let stopped = try await startDomainRuntime(on: storage)
            let fileURL = try await createSavedWorkspace(workspace, in: stopped, storage: storage)
            let recoveryFileURL = try await createSavedWorkspace(recoveryCopy, in: stopped, storage: storage)
            let recoveryBytes = try Data(contentsOf: recoveryFileURL)
            // The app stops between the working commit and the save that would write the file.
            try await commitWorkingDocument(of: workspace.id, in: stopped) { working in
                working.composeTabs[0].promptText = "first journal"
                working.composeTabs[1].promptText = "second journal"
                working.composeTabs.append(ComposeTabState(name: "Added", promptText: "added journal"))
            }
            _ = await stopped.shutdown()

            let runtime = try await startDomainRuntime(on: storage)
            let window = try await restoreWindowAtLaunch(workspace, on: runtime)

            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(window.promptManager.promptText, "first journal", "the editor")
            XCTAssertEqual(
                window.promptManager.currentComposeTabs.map(\.promptText),
                ["first journal", "second journal", "added journal"],
                "the tab strip"
            )
            let restored = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertEqual(restored.currentPromptText, "first journal", "the workspace's own prompt field")

            var addedTab = try XCTUnwrap(window.workspaceManager.activeWorkspace?.composeTabs.last)
            addedTab.promptText = "added after restore"
            window.workspaceManager.updateComposeTab(addedTab)
            await assertSaves(window)
            XCTAssertEqual(
                try savedWorkspace(at: fileURL).composeTabs.map(\.promptText),
                ["first journal", "second journal", "added after restore"]
            )
            let journal = try await runtimeWorkspace(workspace.id, in: runtime)
            XCTAssertNil(journal.snapshot.revisions.dirtyRevision, "the journal after the save")
            XCTAssertEqual(try Data(contentsOf: recoveryFileURL), recoveryBytes, "the recovery copy's file")
        }

        func testSearchDuringALaunchRestoreWaitsForTheRestoredWorkspace() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let workspace = makeWorkspace("Searched While Restoring", prompt: "saved")
            _ = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
            let windowStates = try beginLaunchRestore()
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            // A search takes this ticket when it arrives and waits until its workspace is ready.
            var searchTarget: UUID?
            manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                searchTarget = manager.workspaceSearchReadinessState.ticket?.workspaceID
            }
            windowStates.finishRestoreSessionLoadForTesting(entries: [entry(for: workspace)])
            try await waitUntil("the restore to return") { !window.isWorkspaceRestoreInFlight }

            XCTAssertEqual(manager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(searchTarget, workspace.id)
        }

        func testSwitchBackKeepsEditsTheFileNeverGot() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let target = makeWorkspace("Locked Folder", prompt: "saved")
            let other = makeWorkspace("Other", prompt: "other")
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            _ = try await createSavedWorkspace(other, in: runtime, storage: storage)
            try await switchWindow(window, to: target.id)
            let savedBytes = try Data(contentsOf: fileURL)

            do {
                // Without write permission on the workspace folder the file write fails. The working
                // commit still succeeds, because the runtime keeps the journal in another folder.
                let folder = fileURL.deletingLastPathComponent().path
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
                window.promptManager.promptText = "edited"
                try await waitUntil("the typed text to reach the workspace") {
                    window.workspaceManager.activeWorkspace?.activeTabPrompt == "edited"
                }
                try await switchWindow(window, to: other.id)
                let journal = try await runtimeWorkspace(target.id, in: runtime)
                XCTAssertEqual(journal.model.activeTabPrompt, "edited", "the journal after the failed save")
                XCTAssertNotNil(journal.snapshot.revisions.dirtyRevision, "the journal after the failed save")
                XCTAssertEqual(try Data(contentsOf: fileURL), savedBytes, "the file after the failed save")
                try await switchWindow(window, to: target.id)
            }
            XCTAssertEqual(window.promptManager.promptText, "edited", "the editor after switching back")

            await assertSaves(window)
            XCTAssertEqual(try savedWorkspace(at: fileURL).activeTabPrompt, "edited")
        }

        func testSwitchShowsAFileReplacedWhileTheJournalIsClean() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let target = makeWorkspace("Replaced File", prompt: "saved")
            let other = makeWorkspace("Other", prompt: "other")
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            _ = try await createSavedWorkspace(other, in: runtime, storage: storage)
            try await switchWindow(window, to: target.id)
            // The tab gets a new chat while the switch away writes the file.
            let tab = WorkspaceSelectionIdentity(workspaceID: target.id, tabID: target.composeTabs[0].id)
            try await waitUntil("the tab's first chat", timeout: .seconds(3)) {
                window.workspaceManager.composeTab(for: tab)?.activeChatSessionID != nil
            }
            let store = runtime.workspaceStore
            await store.testSetBeforeSavedPersistence { _ in
                await store.testSetBeforeSavedPersistence(nil)
                await window.oracleViewModel.startNewChatSession(reuseBlankSession: false)
            }
            try await switchWindow(window, to: other.id)
            let journal = try await runtimeWorkspace(target.id, in: runtime)
            XCTAssertNil(journal.snapshot.revisions.dirtyRevision, "the journal after leaving normally")
            let chat = try XCTUnwrap(window.workspaceManager.composeTab(for: tab)?.activeChatSessionID)
            XCTAssertEqual(try savedWorkspace(at: fileURL).composeTabs.first?.activeChatSessionID, chat, "the chat in the file")

            // The version counter also moves without an edit. It can't show that the window's copy
            // is newer.
            window.workspaceManager.markWorkspaceDirty(workspaceID: target.id)
            try replaceFile(at: fileURL, activeTabPrompt: "replaced outside")
            try await switchWindow(window, to: target.id)

            XCTAssertEqual(window.promptManager.promptText, "replaced outside", "the editor after switching back")
        }

        /// The window that switches is the first to look at the file. It tells the runtime, so that another
        /// window's save doesn't bring the old file back.
        func testAFileReplacedOutsideReachesTheOtherWindowThroughASwitch() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let otherManager = await makeDomainRuntimeWindow(on: runtime).workspaceManager
            let target = makeWorkspace("Renamed Outside", prompt: "saved")
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            try await waitUntil("the other window to list the target") { otherManager.workspace(withID: target.id) != nil }
            var replaced = try savedWorkspace(at: fileURL)
            replaced.composeTabs[0].name = "Outside"
            try JSONEncoder().encode(replaced).write(to: fileURL, options: .atomic)

            try await switchWindow(window, to: target.id)
            XCTAssertEqual(window.workspaceManager.activeWorkspace?.composeTabs.map(\.name), ["Outside"])
            let current = try await runtimeWorkspace(target.id, in: runtime)
            XCTAssertEqual(current.model.composeTabs.map(\.name), ["Outside"], "the runtime's document")
            let baseline = window.workspaceManager.debugDomainAuthorityBaseline(for: target.id)
            XCTAssertEqual(baseline.revisions, current.snapshot.revisions)
            XCTAssertEqual(baseline.digest, current.snapshot.document.contentDigest)

            _ = await MCPWindowTestSupport.waitUntil(timeout: .seconds(3)) {
                otherManager.workspace(withID: target.id)?.composeTabs.first?.name == "Outside"
            }
            var tab = try XCTUnwrap(otherManager.workspace(withID: target.id)?.composeTabs.first)
            tab.promptText = "other window"
            XCTAssertTrue(otherManager.updateComposeTabStoredOnly(tab, inWorkspaceID: target.id))
            _ = await otherManager.pollAndSaveStateWithOutcomeAsync(workspaceID: target.id)
            let saved = try savedWorkspace(at: fileURL).composeTabs
            XCTAssertEqual(saved.map(\.name), ["Outside"], "the file after the other window's save")
            XCTAssertEqual(saved.map(\.promptText), ["other window"], "the file after the other window's save")
        }

        /// The journal has a preset that the file doesn't have yet.
        func testAPresetChangeElsewhereDoesNotBringBackTheFilesPresets() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            var target = makeWorkspace("Presets", prompt: "saved")
            target.presets = [WorkspacePreset(name: "Saved")]
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            // An older version of the app left this list of workspace files.
            let entry = WorkspaceIndexEntry(id: target.id, name: target.name, isSystemWorkspace: false, isHiddenInMenus: false)
            try JSONEncoder().encode([entry])
                .write(to: storage.appendingPathComponent("Workspaces/workspacesIndex.json"))
            try await switchWindow(window, to: target.id)
            try await commitWorkingDocument(of: target.id, in: runtime) { $0.presets.append(WorkspacePreset(name: "Journal")) }
            try await waitUntil("the window to get the new preset") { manager.activeWorkspace?.presets.count == 2 }

            NotificationCenter.default.post(name: .workspacePresetsDidChange, object: nil, userInfo: ["managerID": UUID()])
            await manager.test_waitForDiskReloads()
            XCTAssertEqual(manager.activeWorkspace?.presets.map(\.name), ["Saved", "Journal"], "after the notice")
            window.promptManager.promptText = "edited"
            await assertSaves(window)
            XCTAssertEqual(try savedWorkspace(at: fileURL).presets.map(\.name), ["Saved", "Journal"], "the file")
        }

        func testSwitchToAWorkspaceTheWindowDoesNotListShowsTheJournal() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            // The window doesn't hear of the workspace that another window creates.
            window.stopDomainWorkspacePresentationBridgeForTesting()
            let target = makeWorkspace("Unlisted", prompt: "saved")
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            // A renamed workspace keeps its folder, so its name doesn't lead to its file anymore.
            try await commitWorkingDocument(of: target.id, in: runtime) {
                $0.activeTabPrompt = "journal"
                $0.name = "Renamed"
            }
            XCTAssertNil(window.workspaceManager.workspace(withID: target.id))

            let result = await window.workspaceManager.requestWorkspaceSwitch(to: target, reason: "test")
            XCTAssertEqual(result, .switched)
            XCTAssertEqual(window.promptManager.promptText, "journal", "the editor")
            window.workspaceManager.markWorkspaceDirty()
            await assertSaves(window)
            XCTAssertEqual(try savedWorkspace(at: fileURL).activeTabPrompt, "journal", "the file")
        }

        func testSwitchToAWorkspaceTheRuntimeDoesNotKnowIsBlocked() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let manager = await makeDomainRuntimeWindow(on: runtime).workspaceManager
            let activeBefore = manager.activeWorkspaceID

            for (label, hasFile, reason) in [
                ("no file", false, "its workspace file is missing"),
                ("only a file", true, "could not be verified for activation")
            ] {
                var unknown = makeWorkspace("Unknown", prompt: "")
                let folder = storage.appendingPathComponent("Workspaces/\(label)", isDirectory: true)
                unknown.customStoragePath = folder
                if hasFile {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try JSONEncoder().encode(unknown).write(to: folder.appendingPathComponent("workspace.json"))
                }
                let result = await manager.requestWorkspaceSwitch(to: unknown, reason: "test")
                guard case let .blocked(message) = result else {
                    XCTFail("\(label): the switch returned \(result)")
                    continue
                }
                XCTAssertTrue(message.contains(reason), "\(label): \(message)")
                XCTAssertNil(manager.workspace(withID: unknown.id), label)
                XCTAssertEqual(manager.activeWorkspaceID, activeBefore, label)
            }
        }

        func testSwitchBackKeepsThisWindowsUnsentTextBesideAnotherWindows() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let target = makeWorkspace("Two Writers", prompt: "saved")
            let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
            try await waitUntil("the window to list the target") {
                window.workspaceManager.workspace(withID: target.id) != nil
            }
            // Without projections the window keeps its own copy and older revisions until it
            // switches, as when the switch runs before another window's commit is projected.
            window.stopDomainWorkspacePresentationBridgeForTesting()
            var ownTab = try XCTUnwrap(window.workspaceManager.workspace(withID: target.id)?.composeTabs.first)
            ownTab.promptText = "this window"
            window.workspaceManager.updateComposeTab(ownTab, markDirty: false)
            try await commitWorkingDocument(of: target.id, in: runtime) { $0.activeTabPrompt = "another window" }

            try await switchWindow(window, to: target.id)
            XCTAssertEqual(window.promptManager.promptText, "this window", "the editor")
            await assertSaves(window)
            let saved = try savedWorkspace(at: fileURL).composeTabs
            XCTAssertEqual(saved.map(\.promptText), ["this window", "another window"], "the file")
            XCTAssertEqual(saved.map(\.name), ["Prompt", "Prompt (other window)"], "the file")
        }

        func testSwitchKeepsANewerProjectionThatArrivesWhileItWaits() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            let system = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))

            let rows = [
                (label: "held answer is dirty", heldAnswerIsDirty: true, isOnlySaved: false),
                (label: "held answer is clean", heldAnswerIsDirty: false, isOnlySaved: false),
                (label: "held answer is saved meanwhile", heldAnswerIsDirty: true, isOnlySaved: true)
            ]
            for (label, heldAnswerIsDirty, isOnlySaved) in rows {
                let newestPrompt = isOnlySaved ? "older journal" : "newer journal"
                let target = makeWorkspace("Newer Projection", prompt: "saved")
                let fileURL = try await createSavedWorkspace(target, in: runtime, storage: storage)
                if heldAnswerIsDirty {
                    try await commitWorkingDocument(of: target.id, in: runtime) { $0.activeTabPrompt = "older journal" }
                }
                try await waitUntil("\(label): the window to list the target") {
                    manager.workspace(withID: target.id)?.activeTabPrompt == (heldAnswerIsDirty ? "older journal" : "saved")
                }
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                    manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                    if isOnlySaved, let current = try? await self.runtimeWorkspace(target.id, in: runtime) {
                        // Writes the same bytes to the file, so only the saved revision changes.
                        _ = await runtime.workspaceStore.execute(.init(
                            operationID: UUID(),
                            expectedWorkspaceRevision: current.snapshot.revisions.workingRevision,
                            origin: .appPresentation(windowID: -1),
                            command: .saveWorkspaceDocument(workspaceID: target.id)
                        ))
                    } else {
                        try? await self.commitWorkingDocument(of: target.id, in: runtime) { $0.activeTabPrompt = newestPrompt }
                    }
                    try? await self.waitUntil("\(label): the newer document's projection") {
                        manager.workspace(withID: target.id)?.activeTabPrompt == newestPrompt
                            && (manager.debugDomainAuthorityBaseline(for: target.id).revisions?.dirtyRevision == nil) == isOnlySaved
                    }
                }
                try await switchWindow(window, to: target.id)
                XCTAssertEqual(window.promptManager.promptText, newestPrompt, "\(label): the editor")
                let newest = try await runtimeWorkspace(target.id, in: runtime)
                XCTAssertEqual(
                    manager.debugDomainAuthorityBaseline(for: target.id).revisions,
                    newest.snapshot.revisions,
                    "\(label): the window's revisions"
                )
                await assertSaves(window)
                XCTAssertEqual(try savedWorkspace(at: fileURL).activeTabPrompt, newestPrompt, "\(label): the file")
                try await switchWindow(window, to: system.id)
            }
        }

        func testSwitchDoesNotBringBackAWorkspaceDeletedWhileItWaits() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let manager = await makeDomainRuntimeWindow(on: runtime).workspaceManager
            let target = makeWorkspace("Deleted", prompt: "saved")
            _ = try await createSavedWorkspace(target, in: runtime, storage: storage)
            try await waitUntil("the window to list the target") { manager.workspace(withID: target.id) != nil }
            let listed = try XCTUnwrap(manager.workspace(withID: target.id))
            manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                _ = await self.otherWriter(on: runtime).delete(
                    workspaceID: target.id,
                    expectedCatalogRevision: nil,
                    expectedWorkspaceRevision: nil
                )
                try? await self.waitUntil("the deletion's projection") { manager.workspace(withID: target.id) == nil }
            }
            let result = await manager.requestWorkspaceSwitch(to: listed, reason: "test")

            guard case let .blocked(message) = result else { return XCTFail("the switch returned \(result)") }
            XCTAssertTrue(message.contains("changed while it was being loaded"), message)
            XCTAssertNil(manager.workspace(withID: target.id), "the window's list")
        }

        func testSwitchKeepsAnEditMadeInThisWindowWhileItWaits() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager

            // The last row stops the window's projections. The document of the answer then reaches the
            // window only during the wait, through a list reload.
            let rows = [
                (label: "the answer is dirty", answerIsDirty: true, documentArrivesFirst: false),
                (label: "the answer is clean", answerIsDirty: false, documentArrivesFirst: false),
                (label: "the answer's document arrives before the edit", answerIsDirty: true, documentArrivesFirst: true)
            ]
            for (label, answerIsDirty, documentArrivesFirst) in rows {
                let target = makeWorkspace("Edited While Loading", prompt: "saved")
                _ = try await createSavedWorkspace(target, in: runtime, storage: storage)
                try await waitUntil("\(label): the window to list the target") {
                    manager.workspace(withID: target.id) != nil
                }
                if documentArrivesFirst {
                    window.stopDomainWorkspacePresentationBridgeForTesting()
                }
                if answerIsDirty {
                    try await commitWorkingDocument(of: target.id, in: runtime) { $0.activeTabPrompt = "journal" }
                }
                let listedPrompt = answerIsDirty && !documentArrivesFirst ? "journal" : "saved"
                try await waitUntil("\(label): the listed copy before the switch") {
                    manager.workspace(withID: target.id)?.activeTabPrompt == listedPrompt
                }
                let listed = try XCTUnwrap(manager.workspace(withID: target.id))
                var editedTab = try XCTUnwrap(listed.composeTabs.first)
                editedTab.promptText = "fresh"
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                    manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                    if documentArrivesFirst {
                        manager.reloadWorkspacesFromDisk()
                        await manager.test_waitForDiskReloads()
                        XCTAssertEqual(manager.workspace(withID: target.id)?.activeTabPrompt, "journal", label)
                    }
                    // The MCP `prompt` tool stores a prompt this way in a workspace that isn't open.
                    XCTAssertTrue(manager.updateComposeTabStoredOnly(editedTab, inWorkspaceID: target.id))
                }
                let result = await manager.requestWorkspaceSwitch(to: listed, reason: "test")

                guard case .blocked = result else {
                    XCTFail("\(label): the switch returned \(result)")
                    continue
                }
                XCTAssertEqual(manager.workspace(withID: target.id)?.activeTabPrompt, "fresh", label)
            }
        }

        func testCancellingASwitchThatDoesNotSaveKeepsSearch() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            let root = try makeTestDirectory(name: "SearchableRoot")
            try "content".write(to: root.appendingPathComponent("Needle.swift"), atomically: true, encoding: .utf8)
            let tab = ComposeTabState(name: "Prompt", promptText: "saved")
            let searchable = WorkspaceModel(
                name: "Searchable \(UUID().uuidString)",
                repoPaths: [root.path],
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            let target = makeWorkspace("Cancelled Target", prompt: "saved")
            _ = try await createSavedWorkspace(searchable, in: runtime, storage: storage)
            _ = try await createSavedWorkspace(target, in: runtime, storage: storage)
            try await switchWindow(window, to: searchable.id)
            try await waitUntil("the window to list the target") { manager.workspace(withID: target.id) != nil }
            let listed = try XCTUnwrap(manager.workspace(withID: target.id))

            var switchTask: Task<WorkspaceSwitchResult, Never>?
            manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                switchTask?.cancel()
            }
            let task = Task { await manager.requestWorkspaceSwitch(to: listed, saveState: false, reason: "test") }
            switchTask = task
            let result = await task.value

            guard case .cancelled = result else { return XCTFail("the switch returned \(result)") }
            XCTAssertEqual(manager.activeWorkspaceID, searchable.id, "the active workspace")
            _ = try await manager.awaitWorkspaceSearchReadiness(timeout: .seconds(5))
            let found = await manager.workspaceSearchService.search("Needle")
            XCTAssertEqual(found.results.map(\.name), ["Needle.swift"], "the search")
        }

        func testSwitchCancelledWhileItWaitsChangesNothing() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            let system = try XCTUnwrap(manager.workspaces.first(where: \.isSystemWorkspace))

            let target = makeWorkspace("Cancelled Switch", prompt: "saved")
            _ = try await createSavedWorkspace(target, in: runtime, storage: storage)
            try await waitUntil("the window to list the target") { manager.workspace(withID: target.id) != nil }
            // The window keeps an older copy than the runtime's answer.
            window.stopDomainWorkspacePresentationBridgeForTesting()
            try await commitWorkingDocument(of: target.id, in: runtime) { $0.activeTabPrompt = "journal only" }
            let listedBefore = try XCTUnwrap(manager.workspace(withID: target.id))
            let baselineBefore = manager.debugDomainAuthorityBaseline(for: target.id)
            manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting {
                manager.setWorkspaceSwitchTargetDidLoadHandlerForTesting(nil)
                await manager.cancelCurrentWorkspaceSwitchAndReturnToSystem()
            }
            // Recovery puts the system workspace back before the switch returns, so the active
            // workspace shows what the cancelled switch did only when recovery begins.
            let recoveryBegan = expectation(description: "recovery begins")
            manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting {
                manager.setWorkspaceSwitchRecoveryWillBeginHandlerForTesting(nil)
                XCTAssertEqual(manager.activeWorkspaceID, system.id, "the active workspace")
                recoveryBegan.fulfill()
            }
            let result = await manager.requestWorkspaceSwitch(to: listedBefore, reason: "test")
            await fulfillment(of: [recoveryBegan], timeout: 1)

            guard case .cancelled = result else { return XCTFail("the switch returned \(result)") }
            XCTAssertEqual(manager.workspace(withID: target.id), listedBefore, "the target's model")
            let baselineAfter = manager.debugDomainAuthorityBaseline(for: target.id)
            XCTAssertEqual(baselineAfter.revisions, baselineBefore.revisions, "the target's revisions")
            XCTAssertEqual(baselineAfter.digest, baselineBefore.digest, "the target's digest")
        }

        func testRenamingAClosedWorkspaceKeepsAPinnedTabsJournalEdit() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            let closed = makeWorkspace("Closed Pinned", prompt: "saved", isPinned: true)
            let fileURL = try await createSavedWorkspace(closed, in: runtime, storage: storage)
            try await waitUntil("the window to list the workspace") {
                manager.workspace(withID: closed.id) != nil
            }
            try await commitWorkingDocument(of: closed.id, in: runtime) { $0.activeTabPrompt = "journal" }
            try await waitUntil("the window to receive the dirty document") {
                manager.debugDomainAuthorityBaseline(for: closed.id).revisions?.dirtyRevision != nil
            }

            let listed = try XCTUnwrap(manager.workspace(withID: closed.id))
            let newName = "Renamed \(UUID().uuidString)"
            manager.renameWorkspace(listed, newName: newName)
            try await waitUntil("the rename to reach the file") {
                (try? self.savedWorkspace(at: fileURL))?.name == newName
            }
            XCTAssertEqual(try savedWorkspace(at: fileURL).composeTabs.map(\.promptText), ["journal"])
        }

        func testRenamingAnotherWorkspaceKeepsAPendingEditInAPinnedTab() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let otherWindow = await makeDomainRuntimeWindow(on: runtime)
            let manager = window.workspaceManager
            let pinned = makeWorkspace("Pinned", prompt: "saved", isPinned: true)
            let unrelated = makeWorkspace("Unrelated", prompt: "unrelated")
            let fileURL = try await createSavedWorkspace(pinned, in: runtime, storage: storage)
            _ = try await createSavedWorkspace(unrelated, in: runtime, storage: storage)
            try await waitUntil("both windows to list both workspaces") {
                [window, otherWindow].allSatisfy { listing in
                    [pinned.id, unrelated.id].allSatisfy { listing.workspaceManager.workspace(withID: $0) != nil }
                }
            }
            // The other window's rename then reaches this window only through the list notification.
            window.stopDomainWorkspacePresentationBridgeForTesting()
            func renameUnrelatedElsewhere(to newName: String) async throws {
                let listed = try XCTUnwrap(otherWindow.workspaceManager.workspace(withID: unrelated.id))
                otherWindow.workspaceManager.renameWorkspace(listed, newName: newName)
                try await waitUntil("this window to reload the list for \(newName)") {
                    manager.workspace(withID: unrelated.id)?.name == newName
                }
            }

            var pinnedTab = try XCTUnwrap(manager.workspace(withID: pinned.id)?.composeTabs.first)
            pinnedTab.promptText = "pending"
            XCTAssertTrue(manager.updateComposeTabStoredOnly(pinnedTab, inWorkspaceID: pinned.id))
            try await renameUnrelatedElsewhere(to: "First \(UUID().uuidString)")
            XCTAssertEqual(manager.workspace(withID: pinned.id)?.activeTabPrompt, "pending", "the listed copy")

            let newName = "Renamed \(UUID().uuidString)"
            try manager.renameWorkspace(XCTUnwrap(manager.workspace(withID: pinned.id)), newName: newName)
            try await waitUntil("the pinned workspace's rename to reach the file") {
                (try? self.savedWorkspace(at: fileURL))?.name == newName
            }
            XCTAssertEqual(try savedWorkspace(at: fileURL).activeTabPrompt, "pending", "the file")

            try await commitWorkingDocument(of: pinned.id, in: runtime) { $0.activeTabPrompt = "another window" }
            try await renameUnrelatedElsewhere(to: "Second \(UUID().uuidString)")
            XCTAssertEqual(manager.workspace(withID: pinned.id)?.activeTabPrompt, "another window", "a real change")
        }

        // MARK: - Fixture

        /// Creates saved workspaces on disk, so a new window's catalog contains them.
        private func makeSavedWorkspaces(count: Int) async throws -> [WorkspaceModel] {
            let persister = makeWindow()
            await persister.workspaceManager.awaitInitialized()
            let announcements = WorkspaceListChangeCounter()
            let workspaces = (1 ... count).map {
                persister.workspaceManager.createWorkspace(name: "Launch Restore \($0) \(UUID().uuidString)", repoPaths: [])
            }
            // Teardown blocks run in reverse order, so this runs after every window has closed.
            addTeardownBlock { @MainActor in
                for workspace in workspaces {
                    let outcome = await persister.workspaceManager.deleteWorkspaceAsync(workspace)
                    XCTAssertEqual(outcome, .deleted)
                }
                persister.beginClose()
                await persister.tearDown()
            }
            // Workspace creation persists on a background task and then announces the new catalog.
            // Windows created after every announcement load the workspaces and get no late reload,
            // which could put a restoring window back on the workspace it showed before.
            try await waitUntil("the saved workspaces' creation to be announced") {
                announcements.count >= count
            }
            return workspaces
        }

        /// Puts the shared manager in the launch state, before the saved session has loaded.
        private func beginLaunchRestore() throws -> WindowStatesManager {
            let windowStates = WindowStatesManager.shared
            guard windowStates.allWindows.isEmpty else {
                throw LaunchRestoreFixtureError.windowsAlreadyRegistered(windowStates.allWindows.map(\.windowID))
            }
            windowStates.beginRestoreSessionLoadForTesting()
            addTeardownBlock { @MainActor in
                // Reset before closing: closing a restoring window wakes the launch restore.
                windowStates.resetLaunchRestoreForTesting()
                AppWindowOpener.shared.resetForTesting()
                for hold in self.restoreHolds {
                    await hold.open()
                }
                for window in self.registeredWindows {
                    window.beginClose()
                    await window.tearDown()
                    await window.workspaceFilesViewModel.stopFileWatchers()
                    windowStates.unregisterWindowState(window)
                }
            }
            return windowStates
        }

        /// Stands in for SwiftUI's `openWindow` and counts requests. `body` runs synchronously for
        /// each request and may register a window in the same call.
        private func installOpener(_ body: @escaping () -> Void = {}) -> OpenRequestCounter {
            let counter = OpenRequestCounter()
            AppWindowOpener.shared.installForTesting {
                counter.requestCount += 1
                body()
            }
            return counter
        }

        private func makeWindow() -> WindowState {
            MCPWindowTestSupport.makeWindowWithoutAutoStart()
        }

        private func register(_ window: WindowState) {
            registeredWindows.append(window)
            WindowStatesManager.shared.registerWindowState(window)
        }

        /// Holds `window`'s restore once its switch to one of `workspaceIDs` holds the activation
        /// lease, before the switch begins.
        private func holdRestore(of window: WindowState, onlyFor workspaceIDs: Set<UUID>) -> WindowRestoreHold {
            let hold = WindowRestoreHold()
            restoreHolds.append(hold)
            window.workspaceManager.setWorkspaceActivationLeaseDidAcquireHandlerForTesting { workspaceID in
                guard workspaceIDs.contains(workspaceID) else { return }
                await hold.enterAndWait(workspaceID: workspaceID)
            }
            return hold
        }

        private func waitForHold(_ hold: WindowRestoreHold, _ description: String) async throws -> UUID? {
            try await waitUntil("\(description) to reach its hold") {
                await hold.workspaceID != nil
            }
            return await hold.workspaceID
        }

        private func captureIDs() -> [UUID?] {
            WindowStatesManager.shared.captureCurrentSessionForTesting().windows.map(\.workspaceID)
        }

        private func entry(for workspace: WorkspaceModel) -> WindowSessionEntry {
            WindowSessionEntry(
                windowKind: .standard,
                workspaceID: workspace.id,
                workspaceName: workspace.name,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: false,
                workspaceInstanceNumber: nil
            )
        }

        // MARK: - Runtime fixture

        /// Returns the window once its restore has returned.
        private func restoreWindowAtLaunch(_ workspace: WorkspaceModel, on runtime: MCPDomainRuntime) async throws -> WindowState {
            let windowStates = try beginLaunchRestore()
            let window = await makeDomainRuntimeWindow(on: runtime)
            windowStates.finishRestoreSessionLoadForTesting(entries: [entry(for: workspace)])
            try await waitUntil("the restore to return") { !window.isWorkspaceRestoreInFlight }
            return window
        }

        private func openWorkspaceWithSelectedLine(restoring: Bool) async throws -> (WindowState, WorkspaceModel, URL) {
            let root = try makeTestDirectory()
            let path = root.appendingPathComponent("1.txt").path
            try "first\nsecond\nthird\n".write(toFile: path, atomically: true, encoding: .utf8)
            let selection = StoredSelection(selectedPaths: [path], slices: [path: [LineRange(start: 1, end: 1)]])
            let tab = ComposeTabState(name: "One", selection: selection)
            let workspace = WorkspaceModel(
                name: "Selected lines \(UUID().uuidString)", repoPaths: [root.path], composeTabs: [tab], activeComposeTabID: tab.id
            )
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window: WindowState
            let fileURL: URL
            if restoring {
                fileURL = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
                _ = await runtime.shutdown()
                let restarted = try await startDomainRuntime(on: storage)
                window = try await restoreWindowAtLaunch(workspace, on: restarted)
            } else {
                window = await makeDomainRuntimeWindow(on: runtime)
                fileURL = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
                try await switchWindow(window, to: workspace.id)
            }
            // If a reload after the switch comes back, it has to finish before the assertions.
            await window.workspaceFilesViewModel.waitForPendingPresentationTasks()
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, workspace.id)
            return (window, workspace, fileURL)
        }

        private func makeWorkspace(_ label: String, prompt: String, isPinned: Bool = false) -> WorkspaceModel {
            let tab = ComposeTabState(name: "Prompt", isPinned: isPinned, promptText: prompt)
            return WorkspaceModel(
                name: "\(label) \(UUID().uuidString)",
                repoPaths: [],
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
        }

        /// Replaces a workspace's file the way another program does.
        private func replaceFile(at fileURL: URL, activeTabPrompt: String) throws {
            var replaced = try savedWorkspace(at: fileURL)
            replaced.activeTabPrompt = activeTabPrompt
            try JSONEncoder().encode(replaced).write(to: fileURL, options: .atomic)
        }

        private func assertSaves(_ window: WindowState, file: StaticString = #filePath, line: UInt = #line) async {
            let outcome = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync()
            guard case .persisted = outcome else {
                XCTFail("the save returned \(outcome)", file: file, line: line)
                return
            }
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(10),
            _ condition: @MainActor () async -> Bool
        ) async throws {
            guard await MCPWindowTestSupport.waitUntil(timeout: timeout, condition) else {
                throw LaunchRestoreFixtureError.timedOut(description)
            }
        }
    }

    private extension WorkspaceModel {
        /// The prompt of the tab the editor shows.
        var activeTabPrompt: String? {
            get { composeTabs.first { $0.id == activeComposeTabID }?.promptText }
            set {
                guard let newValue,
                      let index = composeTabs.firstIndex(where: { $0.id == activeComposeTabID })
                else { return }
                composeTabs[index].promptText = newValue
            }
        }
    }

    @MainActor
    private final class OpenRequestCounter {
        var requestCount = 0
    }

    /// Counts `.workspaceListDidChange` posts from its creation on. A workspace manager posts one
    /// after a created workspace reaches disk, and every other open window reloads its catalog when
    /// it receives one. A reload that starts before a window's restore switch commits applies the
    /// workspace that was active when it started, so tests create their windows after the posts.
    @MainActor
    final class WorkspaceListChangeCounter {
        private(set) var count = 0
        private var subscription: AnyCancellable?

        init() {
            // Workspace managers post on the main actor.
            subscription = NotificationCenter.default.publisher(for: .workspaceListDidChange)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.count += 1 }
                }
        }
    }

    /// Holds one restore attempt at its first matching activation until opened.
    actor WindowRestoreHold {
        private(set) var workspaceID: UUID?
        private var isOpen = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait(workspaceID: UUID) async {
            guard self.workspaceID == nil else { return }
            self.workspaceID = workspaceID
            guard !isOpen else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func open() {
            isOpen = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private enum LaunchRestoreFixtureError: Error, CustomStringConvertible {
        case windowsAlreadyRegistered([Int])
        case timedOut(String)

        var description: String {
            switch self {
            case let .windowsAlreadyRegistered(windowIDs):
                "Another test left windows \(windowIDs) registered with the shared manager."
            case let .timedOut(description):
                "Timed out waiting for \(description)."
            }
        }
    }
#endif
