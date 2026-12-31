import AppKit
import Combine
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import SwiftUI
import XCTest

#if DEBUG
    /// The open context panel of a real window.
    @MainActor
    final class AgentContextPanelTests: XCTestCase {
        /// Token counts after a switch wait while this is true, for ten seconds at most.
        private var areCountsHeld = false

        /// The panel has the new tab's files before the switch is done, because the token count comes last. Opening the
        /// Add list draws the panel again, so the test first waits until the panel enables its controls by itself.
        func testFilesCanBeAddedInTheOpenPanelRightAfterATabSwitch() async throws {
            let stage = try await makeStage()
            let (window, tabs, files) = (stage.window, stage.workspace.composeTabs, stage.files)
            let browseModel = makeBrowseModel(for: window)
            let (context, detailStore) = openPanel(of: window, browseModel: browseModel)
            try await waitUntil("the controls for tab One") { browseModel.mutationRouteProof?.identity.tabID == tabs[0].id }
            let oldSource = context.makeExportSource()
            // No tab here has codemaps. The panel leaves an empty list when it gets the next tab's files.
            detailStore.filesSubtab = .codemaps

            await switchTab(to: tabs[1], of: window, until: "the panel has drawn tab Two") {
                await self.isTrueSoon { detailStore.drawnTabForTesting?.tabID == tabs[1].id }
            }
            try await waitUntil("the controls for tab Two") { browseModel.mutationRouteProof?.identity.tabID == tabs[1].id }
            try await waitUntil("the files of tab Two") { detailStore.filesSubtab == .files }

            // The panel checks each click like this, with the tab that the clicked row was drawn for.
            XCTAssertNil(context.activeSelectionMutationTarget(for: oldSource))
            try await openAddList(of: browseModel, in: context)
            try await waitUntil("the list of tab Two") { self.canAddFiles(in: browseModel) }
            XCTAssertTrue(try browseModel.toggleContainer(.root(XCTUnwrap(browseModel.roots.first).id)))
            try await waitUntil("both files in tab Two") { Set(stage.storedFiles(of: tabs[1])) == Set(files) }
            XCTAssertEqual(stage.storedFiles(of: tabs[0]), [files[0]])
        }

        func testPromptCountsTheFilesSelectedJustBeforeATabSwitchEnds() async throws {
            let stage = try await makeStage()
            let (window, tab) = (stage.window, stage.workspace.composeTabs[1])
            // An automatic count that starts early in the switch would be held in place of the final one.
            let counter = window.promptManager.tokenCountingViewModel
            counter.suspendAutomaticRecounts()
            defer { counter.resumeAutomaticRecounts() }
            window.promptManager.updateCodeMapUsage(.selected)
            let list = AgentSelectedFilesModelCoordinator()
            let (context, _) = openPanel(of: window, browseModel: makeBrowseModel(for: window), list: list, tab: .prompt)
            try await waitUntil("the first tab's list") { list.completedModelMatches(context.modelRequestIdentity) }

            // The drawer has to see both lists of files before the switch ends. Otherwise Prompt's ordinary change
            // handler can pick up the new files after the switch.
            let previous = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            defer { AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previous) }
            func redrawPanel() async -> Bool {
                func draws() -> Int {
                    let counters = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int]
                    return counters?["ui.body.contextDrawer"] ?? 0
                }
                let before = draws()
                window.promptManager.objectWillChange.send()
                return await isTrueSoon { draws() > before }
            }

            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: tab.id)
            let selection = StoredSelection(selectedPaths: stage.files)
            await switchTab(to: tab, of: window, until: "Prompt has ignored the new selection") {
                guard await self.isTrueSoon({ list.completedModelMatches(context.modelRequestIdentity) }),
                      await redrawPanel() else { return false }
                _ = await window.selectionCoordinator.persistSelection(selection, for: identity, source: .mcpTabContext)
                guard await redrawPanel() else { return false }
                // The drawer loads new files itself until it has drawn the first list. Then only Prompt is left to do it.
                return !list.isLoading && !list.completedModelMatches(context.modelRequestIdentity)
            }

            let request = context.modelRequestIdentity
            XCTAssertEqual(request.codeMapUsage, .selected)
            XCTAssertEqual(request.exportContextIdentity.selection, selection)
            try await waitUntil("Prompt to resolve both files in tab Two") { list.completedModelMatches(request) }
            // Both files are plain text. Zero distinguishes a completed count from a dash.
            XCTAssertEqual(list.displayedFileCodemapCountReadiness(for: request), .init(file: .known(2), codemap: .known(0)))
            XCTAssertEqual(window.workspaceManager.composeTab(for: identity)?.selection, selection)
        }

        /// The file view doesn't have a file that is gone for the moment. The panel must not store it over the tab.
        func testAFileThatIsGoneForTheMomentStaysSelectedAfterATabSwitch() async throws {
            let stage = try await makeStage(filesOfTabTwo: ["2.txt", "gone.txt"])
            let (window, tabs) = (stage.window, stage.workspace.composeTabs)
            let browseModel = makeBrowseModel(for: window)
            let (_, detailStore) = openPanel(of: window, browseModel: browseModel)
            try await waitUntil("the controls for tab One") { browseModel.mutationRouteProof?.identity.tabID == tabs[0].id }

            // The app stores the file view itself 0.15 seconds after a change, but not during a switch, and before each token
            // count. The switch goes on that long here, and later counts wait, so that only the panel is left to store it.
            areCountsHeld = true
            defer { areCountsHeld = false }
            var settledFiles: [String] = []
            let subscription = window.workspaceFilesViewModel.$selectedFiles
                .debounce(for: .seconds(0.15), scheduler: DispatchQueue.main)
                .sink { settledFiles = $0.map(\.fullPath) }
            defer { subscription.cancel() }
            await switchTab(to: tabs[1], of: window, until: "the panel has drawn tab Two") {
                await self.isTrueSoon {
                    detailStore.drawnTabForTesting?.tabID == tabs[1].id && settledFiles == [stage.files[1]]
                }
            }
            try await waitUntil("the controls for tab Two") { browseModel.mutationRouteProof?.identity.tabID == tabs[1].id }
            XCTAssertEqual(stage.storedFiles(of: tabs[1]), tabs[1].selection.selectedPaths)
        }

        /// A second click on the tab in front loads it again, and an open Add list stays open. Its checkboxes must not work
        /// before it has what an agent selected meanwhile, or a click would take a selected part of a file for nothing.
        func testTheOpenAddListHasWhatAnAgentSelectedDuringAReload() async throws {
            let stage = try await makeStage()
            let (window, tab) = (stage.window, stage.workspace.composeTabs[0])
            let browseModel = makeBrowseModel(for: window)
            let (context, _) = openPanel(of: window, browseModel: browseModel)
            try await waitUntil("the controls") { browseModel.mutationRouteProof?.identity.tabID == tab.id }
            try await openAddList(of: browseModel, in: context)
            try await waitUntil("the Add list") { self.canAddFiles(in: browseModel) }
            let root = try XCTUnwrap(browseModel.roots.first).id
            var selectedCounts: [Int?] = []
            let subscription = browseModel.$mutationRouteProof.dropFirst().sink { proof in
                guard proof != nil else { return }
                selectedCounts.append(browseModel.containerStatus(for: .root(root))?.selectedFileCount)
            }
            defer { subscription.cancel() }

            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: tab.id)
            let selection = StoredSelection(selectedPaths: stage.files, slices: [stage.files[1]: [LineRange(start: 1, end: 1)]])
            await switchTab(to: tab, of: window, until: "the agent's part of a file is stored") {
                guard await self.isTrueSoon({ browseModel.mutationRouteProof == nil }) else { return false }
                Task { _ = await window.selectionCoordinator.persistSelection(selection, for: identity, source: .mcpTabContext) }
                return await self.isTrueSoon { window.workspaceManager.composeTab(with: tab.id)?.selection == selection }
            }
            try await waitUntil("the checkboxes") { !selectedCounts.isEmpty }
            XCTAssertEqual(selectedCounts.first, 2)
        }

        /// A copy of a workspace has the same tab IDs. A row's menu or an Add button can still run after a switch to it.
        func testARowOrAddButtonDrawnForAWorkspaceChangesNothingInItsCopy() async throws {
            let stage = try await makeStage()
            let (window, original) = (stage.window, stage.workspace)
            let copy = try await makeCopy(of: stage)
            let browseModel = makeBrowseModel(for: window)
            let (context, detailStore) = openPanel(of: window, browseModel: browseModel)
            try await waitUntil("the controls for the original") {
                browseModel.mutationRouteProof?.identity.workspaceID == original.id
                    && detailStore.drawnTabForTesting?.workspaceID == original.id
            }
            let oldSource = context.makeExportSource()
            let oldAdd = try XCTUnwrap(detailStore.drawnAddActionForTesting)
            // The panel looks for the copy's files before the folder is there, so its first list is empty.
            var hasEmptyList = false
            window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { _ in
                window.promptManager.objectWillChange.send()
                hasEmptyList = await self.isTrueSoon {
                    browseModel.mutationRouteProof?.identity.workspaceID == copy.id && detailStore.drawnTabForTesting == nil
                }
            }
            defer { window.workspaceManager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil) }
            try await switchWindow(window, to: copy.id)
            XCTAssertTrue(hasEmptyList, "the panel's list before the copy has its folder")
            // Only rows that were loaded for the copy enable them.
            try await waitUntil("the controls for the copy") {
                browseModel.mutationRouteProof?.identity.workspaceID == copy.id
                    && detailStore.drawnTabForTesting?.workspaceID == copy.id
            }

            XCTAssertNil(context.activeSelectionMutationTarget(for: oldSource))
            oldAdd()
            // The Add list opens in a task of its own.
            await Task { @MainActor in }.value
            XCTAssertFalse(browseModel.isActive)
            try XCTUnwrap(detailStore.drawnAddActionForTesting)()
            try await waitUntil("the Add list of the copy") { browseModel.capturedIdentity?.workspaceID == copy.id }
        }

        /// The original can change while its copy is shown, such as through an agent in another window.
        func testAChangeInAWorkspaceLeavesTheAddListOfItsCopyAlone() async throws {
            let stage = try await makeStage()
            let (window, files, tabID) = (stage.window, stage.files, stage.workspace.composeTabs[0].id)
            let copy = try await makeCopy(of: stage)
            let identity = WorkspaceSelectionIdentity(workspaceID: copy.id, tabID: tabID)
            try await switchWindow(window, to: copy.id)
            // The end of a workspace switch clears the line ranges in the file view, so they're only stored after it.
            await window.workspaceFilesViewModel.waitForPendingPresentationTasks()
            let part = StoredSelection(selectedPaths: [files[0]], slices: [files[0]: [LineRange(start: 1, end: 1)]])
            _ = await window.selectionCoordinator.persistSelection(part, for: identity, source: .mcpTabContext)
            let browseModel = makeBrowseModel(for: window)
            let (context, _) = openPanel(of: window, browseModel: browseModel)
            try await waitUntil("the controls") { browseModel.mutationRouteProof?.identity.workspaceID == copy.id }
            try await openAddList(of: browseModel, in: context)
            try await waitUntil("the Add list") { self.canAddFiles(in: browseModel) }

            _ = await window.selectionCoordinator.persistSelection(
                StoredSelection(), for: WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: tabID)
            )
            XCTAssertTrue(try browseModel.toggleContainer(.root(XCTUnwrap(browseModel.roots.first).id)))
            let selection = { window.workspaceManager.composeTab(for: identity)?.selection }
            try await waitUntil("both files in the copy") { Set(selection()?.selectedPaths ?? []) == Set(files) }
            XCTAssertEqual(selection()?.slices, part.slices)
        }

        /// The panel hears of the other window's files before the file view has them. It must not store the old files or text
        /// again then, and two windows must not go on answering each other's saves.
        func testTheOpenPanelFollowsTheOtherWindowAndBothComeToRest() async throws {
            for (panelTab, isAddListOpen) in [(AgentContextDrawerUIStore.Tab.files, false), (.files, true), (.prompt, false)] {
                let stage = try await makeStage()
                let (first, tab) = (stage.window, stage.workspace.composeTabs[0])
                let second = await makeDomainRuntimeWindow(on: stage.runtime)
                try await switchWindow(second, to: stage.workspace.id)
                for window in [first, second] {
                    // The app links a chat to a tab when it's first shown, and saves that.
                    try await waitUntil("the shown tab's chat and file") {
                        window.workspaceManager.composeTab(with: tab.id)?.activeChatSessionID != nil
                            && window.workspaceFilesViewModel.selectedFiles.map(\.fullPath) == [stage.files[0]]
                    }
                    try await waitForACleanVersion(window.workspaceManager)
                }
                let (browseModel, list) = (makeBrowseModel(for: second), AgentSelectedFilesModelCoordinator())
                let (context, detailStore) = openPanel(of: second, browseModel: browseModel, list: list)
                // After a tab switch, the panel also looks up the tab's files for its token count each time.
                for id in [stage.workspace.composeTabs[1].id, tab.id] {
                    await second.promptManager.switchComposeTab(id)
                    try await waitUntil("the panel's controls after a switch") { browseModel.mutationRouteProof?.identity.tabID == id }
                }
                for window in [first, second] {
                    try await waitForACleanVersion(window.workspaceManager)
                }
                if isAddListOpen {
                    try await openAddList(of: browseModel, in: context)
                    try await waitUntil("the Add list") { self.canAddFiles(in: browseModel) }
                }

                detailStore.activeTab = panelTab

                let text = "typed in the first window"
                await first.workspaceFilesViewModel.selectFiles(withPaths: stage.files)
                first.promptManager.promptText = text
                try await waitUntil("the first window's tab") {
                    let stored = first.workspaceManager.composeTab(with: tab.id)
                    return stored?.selection.selectedPaths.count == 2 && stored?.promptText == text
                }
                try await waitForACleanVersion(first.workspaceManager)
                try await waitUntil("both files in the panel, \(panelTab), Add list open: \(isAddListOpen)") {
                    let status = browseModel.roots.first.flatMap { browseModel.containerStatus(for: .root($0.id)) }
                    return list.rowSplit.rows.count == 2 && !list.isLoading && (!isAddListOpen || status?.selectedFileCount == 2)
                }
                try await waitUntilAtRest([first, second], workspaceID: stage.workspace.id, runtime: stage.runtime)
                for window in [first, second] {
                    let stored = window.workspaceManager.composeTab(with: tab.id)
                    XCTAssertEqual(stored?.promptText, text)
                    XCTAssertEqual(window.promptManager.promptText, text)
                    XCTAssertEqual(Set(stored?.selection.selectedPaths ?? []), Set(stage.files))
                }
            }
        }

        /// Two changes can come so close together that the panel gets the list for the first one after the second one.
        func testTheOpenAddListKeepsTheNewestFilesWhenAnOlderListArrives() async throws {
            let stage = try await makeStage()
            let (window, files, tab) = (stage.window, stage.files, stage.workspace.composeTabs[0])
            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: tab.id)
            let part = StoredSelection(selectedPaths: [files[0]], slices: [files[0]: [LineRange(start: 1, end: 1)]])
            var (isOlderListHeld, isNewerListHeld) = (false, false)
            let list = makeList { $0.selectedPaths.isEmpty ? !isOlderListHeld : !isNewerListHeld }
            let browseModel = makeBrowseModel(for: window)
            let (context, detailStore) = openPanel(of: window, browseModel: browseModel, list: list)
            let store = { (selection: StoredSelection) in
                _ = await window.selectionCoordinator.persistSelection(selection, for: identity, source: .mcpTabContext)
            }
            await store(part)
            try await waitUntil("the controls") { browseModel.mutationRouteProof != nil && detailStore.drawnTabForTesting == identity }
            try await openAddList(of: browseModel, in: context)
            try await waitUntil("the Add list") { self.canAddFiles(in: browseModel) }

            // The panel sometimes draws the older list before the second change can come. Only the other order counts.
            var isOlderListLate = false
            for _ in 1 ... 20 where !isOlderListLate {
                isNewerListHeld = false
                try await waitUntil("the list for the part") { detailStore.drawnTabForTesting == identity && !list.isLoading }
                (isOlderListHeld, isNewerListHeld) = (true, true)
                await store(StoredSelection())
                isOlderListHeld = false
                let deadline = ContinuousClock.now + .seconds(10)
                while list.model?.source.selection != StoredSelection(), ContinuousClock.now < deadline {
                    await Task.yield()
                }
                isOlderListLate = detailStore.drawnTabForTesting != nil
                await store(part)
                try await waitUntil("the older, empty list in the panel") { detailStore.drawnTabForTesting == nil }
            }
            XCTAssertTrue(isOlderListLate, "the older list was always drawn before the second change")

            try await addTheFolder(in: browseModel, of: window, to: identity, after: part)
            isNewerListHeld = false
        }

        /// Another window's save can arrive after a click on Add and before its list opens.
        func testTheAddListHasWhatWasSavedJustAfterTheClick() async throws {
            let stage = try await makeStage()
            let (window, files, tab) = (stage.window, stage.files, stage.workspace.composeTabs[0])
            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: tab.id)
            let part = StoredSelection(selectedPaths: [files[0]], slices: [files[0]: [LineRange(start: 1, end: 1)]])
            var isListHeld = false
            let list = makeList { _ in !isListHeld }
            let browseModel = makeBrowseModel(for: window)
            let (_, detailStore) = openPanel(of: window, browseModel: browseModel, list: list)
            let store = { (selection: StoredSelection) in
                _ = await window.selectionCoordinator.persistSelection(selection, for: identity, source: .mcpTabContext)
            }
            await store(StoredSelection(selectedPaths: [files[1]]))
            try await waitUntil("the other file and the controls") {
                list.model?.source.selection.selectedPaths == [files[1]] && !list.isLoading && browseModel.mutationRouteProof != nil
            }

            isListHeld = true
            try XCTUnwrap(detailStore.drawnAddActionForTesting)()
            // Add opens its list in a task of its own. That can't start before this has stored the part.
            await store(part)
            try await waitUntil("the folder") { browseModel.phase == .ready }
            expandRoots(in: browseModel)
            try await waitUntil("the Add list") { self.canAddFiles(in: browseModel) }
            try await addTheFolder(in: browseModel, of: window, to: identity, after: part)
            isListHeld = false
        }

        /// A pick in the composer's `@` list and the send both add their files like this. The app often stores what the file
        /// view shows, also while it sends the message.
        func testAFileTaggedInAMessageStaysInTheTabAndShowsInTheOpenPanel() async throws {
            let (stage, part, list) = try await openPanelWithASelectedLine()
            let stored = await tag(["2.txt"], in: stage)
            XCTAssertEqual(Set(stored?.selectedPaths ?? []), Set(stage.files), "the tab after storing the file view")
            XCTAssertEqual(stored?.slices, part.slices)
            try await waitUntil("both files in the panel") { list.rowSplit.rows.count == 2 && !list.isLoading }
        }

        /// The composer's `@` list starts with the tab's own files, and each send tags the mentioned files once more.
        func testAFileWithASelectedLineKeepsItWhenItIsTagged() async throws {
            let (stage, part, list) = try await openPanelWithASelectedLine()
            // The other file makes the panel load its list again.
            let stored = await tag(["1.txt", "2.txt"], in: stage)
            XCTAssertEqual(stored?.slices, part.slices, "the tab after storing the file view")
            try await waitUntil("both files in the panel") { list.rowSplit.rows.count == 2 && !list.isLoading }
            let row = list.rowSplit.rows.first { $0.displayName == "1.txt" }
            XCTAssertEqual(row?.kind, .slices, "the file in the panel")
            XCTAssertEqual(row?.lineRanges, part.slices[stage.files[0]], "the lines in the panel")
        }

        // MARK: - Helpers

        /// Tab One has only the first line of its file selected, and the panel shows that.
        private func openPanelWithASelectedLine() async throws -> (Stage, StoredSelection, AgentSelectedFilesModelCoordinator) {
            let stage = try await makeStage()
            let (window, file) = (stage.window, stage.files[0])
            let identity = WorkspaceSelectionIdentity(workspaceID: stage.workspace.id, tabID: stage.workspace.composeTabs[0].id)
            let part = StoredSelection(selectedPaths: [file], slices: [file: [LineRange(start: 1, end: 1)]])
            let list = AgentSelectedFilesModelCoordinator()
            _ = openPanel(of: window, browseModel: makeBrowseModel(for: window), list: list)
            _ = await window.selectionCoordinator.persistSelection(part, for: identity, source: .mcpTabContext)
            try await waitUntil("the part in the panel") { list.model?.source.selection == part && !list.isLoading }
            return (stage, part, list)
        }

        /// Tags files in tab One like a pick or a send, and stores what the file view shows after that.
        private func tag(_ names: [String], in stage: Stage) async -> StoredSelection? {
            let (window, tab) = (stage.window, stage.workspace.composeTabs[0])
            await window.agentModeViewModel.promoteSelectionPathsToFullContext(tabID: tab.id, rawPaths: names)
            await window.workspaceFilesViewModel.waitForPendingPresentationTasks()
            window.selectionCoordinator.flushPendingUISelectionToActiveTab()
            return window.workspaceManager.composeTab(with: tab.id)?.selection
        }

        /// Lets the windows save in turn until a whole round changes nothing. A window can save once more shortly after a
        /// change, so the first round isn't quiet yet.
        private func waitUntilAtRest(_ windows: [WindowState], workspaceID: UUID, runtime: MCPDomainRuntime) async throws {
            var last: UInt64?
            for _ in 0 ..< 5 {
                for window in windows {
                    // A window stores typed text and changed files up to 0.4 seconds later. Nothing tells that it has none.
                    try await Task.sleep(for: .milliseconds(500))
                    try await waitForACleanVersion(window.workspaceManager)
                }
                let revision = try await runtimeWorkspace(workspaceID, in: runtime).snapshot.revisions.workingRevision
                if revision == last {
                    return
                }
                last = revision
            }
            throw MCPWindowTestSupport.FixtureError.readinessFailed("the windows still answer each other's saves")
        }

        @MainActor
        private struct Stage {
            let storage: URL
            let runtime: MCPDomainRuntime
            let window: WindowState
            let workspace: WorkspaceModel
            let files: [String]

            func storedFiles(of tab: ComposeTabState) -> [String] {
                window.workspaceManager.composeTab(with: tab.id)?.selection.selectedPaths ?? []
            }
        }

        /// The window shows tab One, which has the first file.
        private func makeStage(filesOfTabTwo: [String] = ["2.txt"]) async throws -> Stage {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            let root = try makeTestDirectory(name: "PanelFiles")
            let files = ["1.txt", "2.txt"].map { root.appendingPathComponent($0).path }
            for file in files {
                try "text".write(toFile: file, atomically: true, encoding: .utf8)
            }
            let tabs = [("One", ["1.txt"]), ("Two", filesOfTabTwo)].map { name, names in
                ComposeTabState(
                    name: name, selection: StoredSelection(selectedPaths: names.map { root.appendingPathComponent($0).path })
                )
            }
            let workspace = WorkspaceModel(
                name: "Panel \(UUID().uuidString)", repoPaths: [root.path], composeTabs: tabs, activeComposeTabID: tabs[0].id
            )
            _ = try await createSavedWorkspace(workspace, in: runtime, storage: storage)
            try await switchWindow(window, to: workspace.id)
            return Stage(storage: storage, runtime: runtime, window: window, workspace: workspace, files: files)
        }

        /// Has the same tabs, with the same IDs.
        private func makeCopy(of stage: Stage) async throws -> WorkspaceModel {
            let copy = WorkspaceModel(
                name: "Copy \(UUID().uuidString)", repoPaths: stage.workspace.repoPaths,
                composeTabs: stage.workspace.composeTabs, activeComposeTabID: stage.workspace.activeComposeTabID
            )
            _ = try await createSavedWorkspace(copy, in: stage.runtime, storage: stage.storage)
            return copy
        }

        /// Holds the switch at its token count, which comes last, until `isReady` returns. It must return by itself.
        private func switchTab(
            to tab: ComposeTabState, of window: WindowState, until description: String,
            isReady: @escaping @MainActor () async -> Bool
        ) async {
            let prompts = window.promptManager
            var answer: Bool?
            prompts.tokenCountingViewModel.setBeforeTokenCalculationForTesting {
                if prompts.isSwitchingComposeTab, answer == nil {
                    answer = false
                    answer = await isReady()
                } else if self.areCountsHeld {
                    _ = await self.isTrueSoon { !self.areCountsHeld }
                }
            }
            addTeardownBlock { @MainActor in prompts.tokenCountingViewModel.setBeforeTokenCalculationForTesting(nil) }
            await prompts.switchComposeTab(tab.id)
            XCTAssertEqual(answer, true, "during the switch: \(description)")
        }

        /// Loads the panel's list like the app does, but keeps each result back until `isReady` returns true for its files.
        private func makeList(_ isReady: @escaping @MainActor (StoredSelection) -> Bool) -> AgentSelectedFilesModelCoordinator {
            AgentSelectedFilesModelCoordinator { request in
                _ = await self.isTrueSoon { isReady(request.source.selection) }
                return try await AgentContextExportResolver.resolveModel(
                    source: request.source, store: request.store, filePathDisplay: request.filePathDisplay, codeMapUsage: request.codeMapUsage
                )
            }
        }

        /// Ticks the folder in the open Add list. That must add the other file and leave the selected part alone.
        private func addTheFolder(
            in browseModel: AgentContextFileBrowseModel, of window: WindowState, to identity: WorkspaceSelectionIdentity,
            after part: StoredSelection
        ) async throws {
            let stored = { window.workspaceManager.composeTab(for: identity)?.selection }
            XCTAssertEqual(stored()?.slices, part.slices)
            XCTAssertTrue(try browseModel.toggleContainer(.root(XCTUnwrap(browseModel.roots.first).id)))
            try await waitUntil("a change in the tab") {
                stored()?.selectedPaths != part.selectedPaths || stored()?.slices != part.slices
            }
            XCTAssertEqual(stored()?.selectedPaths.count, 2)
            XCTAssertEqual(stored()?.slices, part.slices)
        }

        /// Opens the list like the Add button. Only the panel tells it whether it may change files.
        private func openAddList(of browseModel: AgentContextFileBrowseModel, in context: AgentContextExportViewContext) async throws {
            let source = context.makeExportSource()
            try await browseModel.begin(
                target: XCTUnwrap(context.activeSelectionMutationTarget(for: source)),
                lookupContext: AgentContextExportResolver.lookupContext(
                    source: source, store: context.promptManager.workspaceFileContextStore
                ),
                exportRows: [],
                codeMapsGloballyDisabled: false
            )
            expandRoots(in: browseModel)
        }

        /// The list counts a folder's files once the folder is open.
        private func expandRoots(in browseModel: AgentContextFileBrowseModel) {
            for root in browseModel.roots {
                browseModel.toggleExpansion(.root(root.id))
            }
        }

        private func canAddFiles(in browseModel: AgentContextFileBrowseModel) -> Bool {
            let status = browseModel.roots.first.flatMap { browseModel.containerStatus(for: .root($0.id)) }
            return status?.selectedFileCount == 1 && status?.toggleEligibility == .enabled(.full)
        }

        private func makeBrowseModel(for window: WindowState) -> AgentContextFileBrowseModel {
            let selectionCoordinator = window.selectionCoordinator
            return AgentContextFileBrowseModel(
                service: AgentContextFileBrowseService(
                    store: window.promptManager.workspaceFileContextStore,
                    searchService: window.workspaceSearchService
                ),
                estimator: AgentContextFileSizeEstimator()
            ) { paths, targetState, identity, lookupContext in
                await selectionCoordinator.setPreResolvedFilePathsInSelection(
                    paths, targetState: targetState, for: identity, lookupContext: lookupContext
                )
            }
        }

        private func openPanel(
            of window: WindowState, browseModel: AgentContextFileBrowseModel,
            list: AgentSelectedFilesModelCoordinator? = nil, tab: AgentContextDrawerUIStore.Tab = .files
        ) -> (AgentContextExportViewContext, AgentContextDrawerDetailStore) {
            let store = AgentContextDrawerUIStore()
            store.open(tab: tab)
            store.detail.keepsAddActionForTesting = true
            let panel = NSHostingView(rootView: AgentContextControlDrawerView(
                drawerStore: store,
                detailStore: store.detail,
                isPresented: true,
                promptManager: window.promptManager,
                runtimeVM: AgentRuntimeSidebarViewModel(),
                contextBuilderAgentVM: window.contextBuilderAgentViewModel,
                oracleViewModel: window.oracleViewModel,
                selectionCoordinator: window.selectionCoordinator,
                fileBrowseModel: browseModel,
                windowID: window.windowID,
                currentTabID: nil,
                activeAgentSessionID: nil,
                contextLookupIdentity: AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindings: []).identity,
                worktreeBindingsProvider: { _, _ in [] },
                modelCoordinator: list ?? AgentSelectedFilesModelCoordinator()
            ))
            let host = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 700), styleMask: [.borderless], backing: .buffered, defer: false
            )
            host.isReleasedWhenClosed = false
            host.contentView = panel
            panel.layoutSubtreeIfNeeded()
            addTeardownBlock { @MainActor in
                store.detail.drawnAddActionForTesting = nil
                host.contentView = nil
                host.close()
            }
            let context = AgentContextExportViewContext(
                promptManager: window.promptManager,
                selectionCoordinator: window.selectionCoordinator,
                currentTabID: nil,
                activeAgentSessionID: nil,
                worktreeBindingsProvider: { _, _ in [] }
            )
            return (context, store.detail)
        }

        private func isTrueSoon(_ condition: @MainActor () async -> Bool) async -> Bool {
            await MCPWindowTestSupport.waitUntil(timeout: .seconds(10), condition)
        }

        private func waitUntil(_ description: String, _ condition: @MainActor () async -> Bool) async throws {
            guard await isTrueSoon(condition) else {
                throw MCPWindowTestSupport.FixtureError.readinessFailed("timed out waiting for \(description)")
            }
        }
    }
#endif
