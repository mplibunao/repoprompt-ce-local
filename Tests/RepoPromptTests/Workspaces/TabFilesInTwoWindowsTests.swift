import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Two windows show the same tab of a workspace, and each has a file view of its own.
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

        /// Tab One is in front in both windows, with the first files. Tab Two has the second file.
        private func makeStage(selecting count: Int = 1) async throws -> Stage {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            // A window that opens later could already start in the test's workspace.
            let windows = await [makeDomainRuntimeWindow(on: runtime), makeDomainRuntimeWindow(on: runtime)]
            let root = try makeTestDirectory(name: "TabFiles")
            let files = (1 ... 8).map { root.appendingPathComponent("\($0).txt").path }
            for file in files {
                try "first\nsecond\nthird\n".write(toFile: file, atomically: true, encoding: .utf8)
            }
            let tabs = [
                ComposeTabState(name: "One", selection: StoredSelection(selectedPaths: Array(files.prefix(count))), promptText: "First"),
                ComposeTabState(name: "Two", selection: StoredSelection(selectedPaths: [files[1]]), promptText: "Second")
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

        private func waitUntil(_ description: String, _ condition: @MainActor () async -> Bool) async throws {
            guard await MCPWindowTestSupport.waitUntil(timeout: .seconds(10), condition) else {
                throw MCPWindowTestSupport.FixtureError.readinessFailed("timed out waiting for \(description)")
            }
        }
    }
#endif
