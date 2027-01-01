import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// macOS lets one process run 512 file watchers, so a closed window must give its watchers back.
    @MainActor
    final class WindowCloseFileWatcherTests: XCTestCase {
        func testClosingAWindowStopsOnlyItsOwnFileWatchers() async throws {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let folders = try [makeTestDirectory(name: "First").path, makeTestDirectory(name: "Second").path]
            let workspace = WorkspaceModel(name: "Watched \(UUID().uuidString)", repoPaths: folders)
            _ = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
            let staying = await makeDomainRuntimeWindow(on: runtime)
            weak var closedFiles: WorkspaceFilesViewModel?
            weak var closedStore: WorkspaceFileContextStore?
            // The end of this scope drops the test's last strong reference to the closing window.
            do {
                let closing = await makeDomainRuntimeWindow(on: runtime)
                closedFiles = closing.workspaceFilesViewModel
                closedStore = closing.workspaceFileContextStore
                for window in [closing, staying] {
                    try await switchWindow(window, to: workspace.id)
                    let isWatching = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                        let watched = await self.watcherStates(in: window)
                        return watched.values.allSatisfy(\.self) && Set(folders).isSubset(of: watched.keys)
                    }
                    XCTAssertTrue(isWatching, "the window watches its folders before the close")
                }
                // A switch loads `_git_data`, the app's own folder, after it returns.
                await closing.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
                let shownFolders = closing.workspaceFilesViewModel.rootFolders.map(\.fullPath)
                XCTAssertTrue(Set(folders).isSubset(of: shownFolders), "the window shows its folders before the close")

                closing.beginClose()
                WindowStatesManager.shared.unregisterWindowState(closing)
                await closing.tearDown()

                let closed = await watcherStates(in: closing)
                XCTAssertEqual(closed.filter(\.value).keys.sorted(), [], "the closed window's running watchers")
                // Unloading them would change what the closing window's views show.
                XCTAssertTrue(Set(folders).isSubset(of: closed.keys), "the closed window's folders stay loaded")
                XCTAssertEqual(
                    closing.workspaceFilesViewModel.rootFolders.map(\.fullPath),
                    shownFolders,
                    "the folders the closed window shows"
                )
            }

            _ = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { closedFiles == nil && closedStore == nil }
            XCTAssertNil(closedFiles, "the closed window's file list is still in memory")
            XCTAssertNil(closedStore, "the closed window's file store is still in memory")
            let open = await watcherStates(in: staying)
            XCTAssertEqual(folders.map { open[$0] }, [true, true], "the open window's watchers on the same folders")
        }

        func testAFolderStillLoadingAtTheCloseStartsNoWatcher() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await store.loadRoot(path: makeTestDirectory().path)
            addTeardownBlock { await store.unloadRoot(id: root.id) }
            let didBeginToStart = expectation(description: "the folder begins to start its watcher")
            didBeginToStart.assertForOverFulfill = false
            let (held, release) = AsyncStream<Void>.makeStream()
            await store.setWatcherPublisherIngressDidOpenHandler { _, _ in
                didBeginToStart.fulfill()
                for await _ in held {}
            }

            let start = Task { try await store.startWatchingRoot(id: root.id) }
            await fulfillment(of: [didBeginToStart], timeout: 5)
            let didClose = expectation(description: "the close ends while the start is still held")
            let close = Task {
                await store.stopWatchingForWindowClose()
                didClose.fulfill()
            }
            await fulfillment(of: [didClose], timeout: 5)
            release.finish()
            let didSettle = expectation(description: "the released start and the close end")
            Task {
                _ = await start.result
                await close.value
                didSettle.fulfill()
            }
            guard await XCTWaiter.fulfillment(of: [didSettle], timeout: 5) == .completed else {
                return XCTFail("the released start and the close didn't end")
            }
            do {
                try await start.value
            } catch {
                XCTFail("the closing window would show a load error: \(error)")
            }
            let isWatchingAfterTheHeldStart = try await store.rootWatcherIsActiveForTesting(rootID: root.id)
            XCTAssertFalse(isWatchingAfterTheHeldStart, "a start that was under way")

            try await store.startWatchingRoot(id: root.id)
            let isWatchingAfterALaterStart = try await store.rootWatcherIsActiveForTesting(rootID: root.id)
            XCTAssertFalse(isWatchingAfterALaterStart, "a start after the close")
        }

        /// Whether each loaded folder's watcher runs, by path.
        private func watcherStates(in window: WindowState) async -> [String: Bool] {
            let store = window.workspaceFileContextStore
            var states: [String: Bool] = [:]
            for root in await store.roots() {
                states[root.standardizedFullPath] = try? await store.rootWatcherIsActiveForTesting(rootID: root.id)
            }
            return states
        }
    }
#endif
