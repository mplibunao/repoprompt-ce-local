import Combine
import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

#if DEBUG
    /// Text typed into the Prompt tab's editor reaches the tab it was typed into, and the file.
    @MainActor
    final class PromptEditSaveTests: XCTestCase {
        func testARunningSaveDoesNotMarkNewerTextAsSaved() async throws {
            let row = try await makeRow("a running save", on: makeStage())
            try await typeAndSettle("one", in: row)
            let workspace = try XCTUnwrap(row.manager.activeWorkspace)
            let hold = WindowRestoreHold()
            // Cancelling can't resume the held write, so a failed wait below has to release it.
            addTeardownBlock { await hold.open() }
            await row.stage.runtime.workspaceStore.testSetBeforeWorkingPersistence { workspaceID in
                guard workspaceID == workspace.id else { return }
                await hold.enterAndWait(workspaceID: workspaceID)
            }
            let queuedCommit = Task { await row.manager.debugPublishWorkingDocumentToDomainAuthority(workspace) }
            try await waitUntil("the queued commit to reach its hold") { await hold.workspaceID != nil }
            let save = Task { try await row.manager.saveWorkspaceToFileAsync(workspace) }

            try await typeAndSettle("two", in: row)
            await hold.open()
            _ = try await save.value
            await queuedCommit.value
            try await waitForACleanVersion(row.manager)
            XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["two", "Second"])
        }

        /// A new window adopts the first listed workspace without loading a tab.
        func testTextTypedBeforeTheFirstTabLoadIsSaved() async throws {
            let window = try await makeDomainRuntimeWindow(on: startDomainRuntime(on: makeDomainRuntimeStorage()))
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            XCTAssertNil(window.promptManager.activeComposeTabID, "a tab was loaded")
            window.promptManager.promptText = "typed"
            try await waitForACleanVersion(window.workspaceManager)
            let fileURL = window.workspaceManager.workspaceFileURL(for: workspace)
            XCTAssertEqual(try savedWorkspace(at: fileURL).composeTabs.map(\.promptText), ["typed"])
        }

        func testTypedTextReachesItsOwnTab() async throws {
            let stage = try await makeStage()
            let cases: [(label: String, run: (Row) async throws -> Void)] = [
                ("a selection is mirrored", typedWhileASelectionIsMirrored),
                ("a run is bound to another workspace", typedWithARunInAnotherWorkspace),
                ("files are being selected", typedWhileFilesAreBeingSelected),
                ("saved at once", typedAndSavedAtOnce),
                ("a setting changes at once", typedBeforeASettingChanges),
                ("a save retries at once", typedBeforeASaveRetries),
                ("a Context Builder run ends", typedBeforeAContextBuilderRunEnds),
                ("the new tab loads its files", typedWhileTheNewTabLoads),
                ("the new tab isn't shown yet", typedBeforeTheNewTabIsShown),
                ("a refresh follows at once", typedBeforeARefresh),
                ("another workspace is opened", typedBeforeAWorkspaceSwitch),
                ("a run ends in a hidden workspace", typedAfterARunEndsInAHiddenWorkspace),
                ("a run ends in the same tab", typedBeforeARunEndsInTheSameTab),
                ("the tab is closed at once", typedBeforeTheTabIsClosed),
                ("another window saved newer text", anotherWindowSavedNewerText),
                // Last, because it stops the window's projections.
                ("another workspace is renamed", typedBeforeAnotherWorkspaceIsRenamed)
            ]
            for (label, run) in cases {
                do {
                    try await run(makeRow(label, on: stage))
                } catch {
                    XCTFail("\(label): \(error)")
                }
            }
        }

        // MARK: - Rows

        private func typedWhileASelectionIsMirrored(_ row: Row) async throws {
            let selection = StoredSelection(selectedPaths: [row.stage.files[1]])
            let coordinator = row.stage.window.selectionCoordinator
            _ = await coordinator.persistSelection(
                selection,
                for: row.identity(row.first),
                source: .runtimeMutation,
                mirrorToUIIfActive: false
            )
            let run = try bindRun(to: row.identity(row.first), in: row)
            try await coordinator.withApplyingSelectionMirror {
                row.editor.promptText = "typed"
                try await waitUntil("the tab to get the text") { row.storedTab(row.first)?.promptText == "typed" }
                XCTAssertEqual(context(of: run, in: row)?.promptText, "typed", "\(row.label): the run's prompt")
                await endRun(run, in: row)
                try await assertSaved(row, first: "typed", editor: "typed")
            }
            let savedSelection = try savedWorkspace(at: row.fileURL).composeTabs.first?.selection
            XCTAssertEqual(savedSelection?.selectedPaths, selection.selectedPaths, row.label)
        }

        /// Stored text is passed only to the runs bound to this window's tab.
        private func typedWithARunInAnotherWorkspace(_ row: Row) async throws {
            let tab = row.identity(row.first)
            let other = try await addUnshownWorkspace(on: row.stage, firstTab: XCTUnwrap(row.storedTab(row.first)))
            let otherTab = WorkspaceSelectionIdentity(workspaceID: other.id, tabID: tab.tabID)
            let run = try bindRun(to: tab, in: row)
            let otherRun = try bindRun(to: otherTab, in: row)
            let otherSelection = StoredSelection(selectedPaths: [row.stage.files[1]])
            row.stage.window.mcpServer.tabContextByConnectionID[otherRun.connectionID]?.promptText = "other run"
            row.stage.window.mcpServer.tabContextByConnectionID[otherRun.connectionID]?.selection = otherSelection
            try await row.stage.window.selectionCoordinator.withApplyingSelectionMirror {
                row.editor.promptText = "typed"
                try await waitUntil("the tab to get the text") { row.storedTab(row.first)?.promptText == "typed" }
                await finishQueuedMainWork()
                XCTAssertEqual(context(of: run, in: row)?.promptText, "typed", "\(row.label): the tab's run")
                XCTAssertEqual(context(of: otherRun, in: row)?.promptText, "other run", "\(row.label): the other run")
                XCTAssertEqual(context(of: otherRun, in: row)?.selection, otherSelection, "\(row.label): the other run")
                await endRun(otherRun, in: row)
                XCTAssertEqual(row.manager.composeTab(for: otherTab)?.promptText, "other run", row.label)
                await endRun(run, in: row)
                XCTAssertEqual(row.storedTab(row.first)?.promptText, "typed", row.label)
            }
        }

        private func typedWhileFilesAreBeingSelected(_ row: Row) async throws {
            var promptAtSave: String?
            let subscription = row.stage.window.workspaceFilesViewModel.$selectedFiles.dropFirst().prefix(1).sink { _ in
                row.editor.promptText = "typed"
                row.manager.pollAndSaveState()
                promptAtSave = row.storedTab(row.first)?.promptText
            }
            defer { subscription.cancel() }
            await row.manager.applySelectionMirrorAttempt(
                StoredSelection(selectedPaths: [row.stage.files[1]]),
                forTabID: row.first,
                workspaceID: row.workspace.id
            )
            XCTAssertEqual(promptAtSave, "typed", "\(row.label): the stored tab during the save")
            try await assertSaved(row, first: "typed", editor: "typed")
        }

        private func typedAndSavedAtOnce(_ row: Row) async throws {
            // Without an active session, the settings step of a save does nothing.
            row.stage.window.contextBuilderAgentViewModel.contextBuilderInstructions = "settings"
            XCTAssertEqual(row.storedTab(row.first)?.contextBuilder.instructions, "settings", row.label)
            try await typeAndSettle("typed", in: row)
            try await waitForACleanVersion(row.manager)
            row.editor.promptText = "timed save"
            let outcome = await row.manager.pollAndSaveStateWithOutcomeAsync(source: .pollTimer)
            XCTAssertNotEqual(outcome, .notRequired(workspaceID: row.workspace.id), "\(row.label): the timed save")
            try await assertSaved(row, first: "timed save", editor: "timed save")

            var tabStripUpdates = 0
            let subscription = row.editor.$currentComposeTabs.dropFirst().sink { _ in tabStripUpdates += 1 }
            defer { subscription.cancel() }
            row.editor.promptText = "command S"
            row.manager.pollAndSaveState()
            XCTAssertEqual(tabStripUpdates, 0, "\(row.label): unchanged settings were written again")
            try await assertSaved(row, first: "command S", editor: "command S")
        }

        private func typedBeforeASettingChanges(_ row: Row) async throws {
            row.editor.promptText = "typed"
            row.stage.window.contextBuilderAgentViewModel.contextBuilderInstructions = "changed"
            XCTAssertEqual(row.storedTab(row.first)?.contextBuilder.instructions, "changed", row.label)
            XCTAssertEqual(row.editor.promptText, "typed", "\(row.label): the editor before a save")
            try await assertSaved(row, first: "typed", editor: "typed")
        }

        private func typedBeforeASaveRetries(_ row: Row) async throws {
            // Afterwards nothing but the text typed below moves the version.
            try await typeAndSettle("settled", in: row)
            let retried = expectation(description: "\(row.label): the retry")
            row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, remainingRetryCount in
                guard workspaceID == row.workspace.id else { return }
                await MainActor.run {
                    guard remainingRetryCount > 0 else {
                        XCTAssertEqual(row.storedTab(row.first)?.promptText, "typed", "\(row.label): the tab at the retry")
                        retried.fulfill()
                        return
                    }
                    row.editor.promptText = "typed"
                    row.manager.markWorkspaceDirty()
                }
            }
            row.manager.markWorkspaceDirty()
            let outcome = await row.manager.pollAndSaveStateWithOutcomeAsync()
            row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            await fulfillment(of: [retried], timeout: 0)
            switch outcome {
            case .persisted:
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.first?.promptText, "typed", row.label)
            case let .rejected(rejection) where rejection.category == .localSavePreparationRetryExhausted:
                // On a slow machine the version can move again during the retry, and then the save gives up.
                break
            default:
                XCTFail("\(row.label): \(outcome)")
            }
        }

        private func typedBeforeAContextBuilderRunEnds(_ row: Row) async throws {
            row.editor.promptText = ""
            try await waitForACleanVersion(row.manager)
            XCTAssertEqual(row.storedTab(row.first)?.promptText, "", row.label)
            let session = ContextBuilderAgentViewModel.TabSession(tabID: row.first)
            let record = ContextBuilderRunRecord(
                runID: UUID(),
                tabID: row.first,
                session: session,
                ownership: session.beginRunAttempt(source: "prompt-edit-test"),
                origin: .ui,
                agentKind: .claudeCode,
                modelRaw: AgentModel.defaultModel.rawValue,
                continuation: nil
            )
            let contextBuilder = row.stage.window.contextBuilderAgentViewModel
            XCTAssertTrue(contextBuilder.registerRunRecordForTesting(record, makeCurrent: true), row.label)
            _ = record.output.append("output", messageID: nil)

            row.editor.promptText = "typed"
            XCTAssertTrue(contextBuilder.finalizeRunForTesting(record, outcome: .completed), row.label)
            XCTAssertEqual(session.lastAgentOutput, "output", row.label)
            XCTAssertFalse(session.usedAgentOutputAsPrompt, row.label)
            await record.awaitTeardownSettlement()
            try await assertSaved(row, first: "typed", editor: "typed")
        }

        private func typedWhileTheNewTabLoads(_ row: Row) async throws {
            row.manager.setComposeTabFastStateDidApplyHandlerForTesting { tabID in
                row.manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                XCTAssertEqual(tabID, row.second, row.label)
                row.editor.promptText = "typed"
                row.manager.pollAndSaveState()
                XCTAssertEqual(row.storedTab(row.second)?.promptText, "typed", "\(row.label): the save during the hold")
            }
            row.editor.promptText = "typed first"
            await row.editor.switchComposeTab(row.second)
            try await assertSaved(row, first: "typed first", second: "typed", editor: "typed")
        }

        private func typedBeforeTheNewTabIsShown(_ row: Row) async throws {
            var replaced = try XCTUnwrap(row.storedTab(row.second))
            replaced.promptText = "replaced"
            // Posted when the second tab is selected, before its text is in the editor.
            let subscription = NotificationCenter.default.publisher(for: .activeComposeTabChanged)
                .filter { $0.userInfo?["windowID"] as? Int == row.stage.window.windowID }
                .prefix(1)
                .sink { _ in
                    MainActor.assumeIsolated {
                        XCTAssertEqual(row.manager.activeWorkspace?.activeComposeTabID, row.second, row.label)
                        XCTAssertEqual(row.editor.promptText, "First", "\(row.label): the editor")
                        row.manager.updateComposeTab(replaced)
                        let read = row.manager.collectMCPTabContextComposeSnapshot(
                            tabID: row.second,
                            captureActiveUIState: true,
                            flushPendingUISelection: false
                        )
                        XCTAssertEqual(read?.snapshot.promptText, "replaced", "\(row.label): the second tab")
                        row.editor.promptText = "typed"
                    }
                }
            defer { subscription.cancel() }
            await row.editor.switchComposeTab(row.second)
            try await assertSaved(row, first: "typed", second: "replaced", editor: "replaced")
        }

        private func typedBeforeARefresh(_ row: Row) async throws {
            var capturedPrompt: String?
            row.manager.setComposeTabFastStateDidApplyHandlerForTesting { _ in
                row.manager.setComposeTabFastStateDidApplyHandlerForTesting(nil)
                // Until the tab is loaded, only the capture writes this copy.
                capturedPrompt = row.manager.activeWorkspace?.currentPromptText
            }
            row.editor.promptText = "typed"
            await row.manager.refreshWorkspace(soft: true, for: row.workspace)
            XCTAssertEqual(capturedPrompt, "typed", "\(row.label): the capture")
            try await assertSaved(row, first: "typed", editor: "typed")
        }

        private func typedBeforeAWorkspaceSwitch(_ row: Row) async throws {
            let destination = try await addUnshownWorkspace(on: row.stage)
            try await typeAndSettle("settled", in: row)
            try await waitForACleanVersion(row.manager)
            row.editor.promptText = "typed"
            try await switchWindow(row.stage.window, to: destination.id)
            // Only the switch has saved the old workspace since.
            let saved = try savedWorkspace(at: row.fileURL).composeTabs
            XCTAssertEqual(saved.first { $0.id == row.first }?.promptText, "typed", "\(row.label): the old workspace's file")
            XCTAssertEqual(row.editor.promptText, "First", "\(row.label): the editor on the new workspace")
        }

        private func typedAfterARunEndsInAHiddenWorkspace(_ row: Row) async throws {
            let hidden = try await addUnshownWorkspace(on: row.stage)
            let hiddenTab = WorkspaceSelectionIdentity(workspaceID: hidden.id, tabID: hidden.composeTabs[0].id)
            try await endRun(bindRun(to: hiddenTab, in: row), prompt: "run result", in: row)
            row.editor.promptText = "typed after the run"
            try await assertSaved(row, first: "typed after the run", editor: "typed after the run")
            XCTAssertEqual(row.manager.composeTab(for: hiddenTab)?.promptText, "run result", row.label)
            let typed = row.manager.workspaces.flatMap(\.composeTabs).filter { $0.promptText == "typed after the run" }
            XCTAssertEqual(typed.map(\.id), [row.first], row.label)
        }

        private func typedBeforeARunEndsInTheSameTab(_ row: Row) async throws {
            row.editor.promptText = "typed"
            try await endRun(bindRun(to: row.identity(row.first), in: row), prompt: "run result", in: row)
            try await assertSaved(row, first: "run result", editor: "run result")
        }

        private func typedBeforeTheTabIsClosed(_ row: Row) async throws {
            row.editor.promptText = "typed"
            _ = await row.editor.closeComposeTab(row.first)
            try await waitForACleanVersion(row.manager)
            XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["Second"], row.label)
            XCTAssertEqual(row.editor.promptText, "Second", row.label)
        }

        private func anotherWindowSavedNewerText(_ row: Row) async throws {
            let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
            try await switchWindow(other, to: row.workspace.id)
            var newer = try XCTUnwrap(other.workspaceManager.composeTab(for: row.identity(row.first)))
            newer.promptText = "newer"
            other.workspaceManager.updateComposeTab(newer)
            await other.workspaceManager.pollAndSaveStateAsync()
            try await waitUntil("this window's tab to get the newer text") {
                row.storedTab(row.first)?.promptText == "newer"
            }
            XCTAssertEqual(row.editor.promptText, "First", "\(row.label): the editor before the save")
            // Only a persisted save makes a changed version clean, so this window has saved afterwards.
            row.manager.markWorkspaceDirty()
            try await assertSaved(row, first: "newer", editor: "newer")

            // The other window closes the tab once it has this window's save. The tab then disappears
            // here without a tab load.
            try await waitUntil("the other window to get this window's save") {
                other.workspaceManager.composeTab(for: row.identity(row.first))?.lastModified
                    == row.storedTab(row.first)?.lastModified
            }
            _ = await other.promptManager.closeComposeTab(row.first)
            try await waitUntil("the editor to show the remaining tab") { row.editor.promptText == "Second" }
            row.editor.promptText = "typed"
            try await waitUntil("the remaining tab to get the text") {
                row.storedTab(row.second)?.promptText == "typed"
            }
        }

        private func typedBeforeAnotherWorkspaceIsRenamed(_ row: Row) async throws {
            let unrelated = try await addUnshownWorkspace(on: row.stage)
            let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
            row.editor.promptText = "typed"
            try await waitUntil("the tab to get the text") { row.storedTab(row.first)?.promptText == "typed" }
            // The rename then reaches this window only through the list reload.
            row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
            let newName = "Renamed \(UUID().uuidString)"
            try other.workspaceManager.renameWorkspace(
                XCTUnwrap(other.workspaceManager.workspace(withID: unrelated.id)),
                newName: newName
            )
            try await waitUntil("the list reload") {
                row.manager.workspace(withID: unrelated.id)?.name == newName
            }
            XCTAssertEqual(row.storedTab(row.first)?.promptText, "typed", "\(row.label): the tab after the reload")
            await row.manager.refreshWorkspace(soft: true, for: row.workspace)
            try await assertSaved(row, first: "typed", editor: "typed")
        }

        // MARK: - Fixture

        /// The window that all rows of a test share.
        private struct Stage {
            let window: WindowState
            let runtime: MCPDomainRuntime
            let storage: URL
            let root: URL
            var files: [String] {
                ["A.swift", "B.swift"].map { root.appendingPathComponent($0).path }
            }
        }

        /// The window on a new workspace with two tabs. The first tab is shown and has a file selected.
        @MainActor
        private struct Row {
            let label: String
            let stage: Stage
            let workspace: WorkspaceModel
            let fileURL: URL

            var manager: WorkspaceManagerViewModel {
                stage.window.workspaceManager
            }

            var editor: PromptViewModel {
                stage.window.promptManager
            }

            var first: UUID {
                workspace.composeTabs[0].id
            }

            var second: UUID {
                workspace.composeTabs[1].id
            }

            func identity(_ tabID: UUID) -> WorkspaceSelectionIdentity {
                WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID)
            }

            func storedTab(_ tabID: UUID) -> ComposeTabState? {
                manager.composeTab(for: identity(tabID))
            }
        }

        private func makeStage() async throws -> Stage {
            let storage = try makeDomainRuntimeStorage()
            let runtime = try await startDomainRuntime(on: storage)
            let stage = try await Stage(
                window: makeDomainRuntimeWindow(on: runtime),
                runtime: runtime,
                storage: storage,
                root: makeTestDirectory(name: "PromptEditFiles")
            )
            for file in stage.files {
                try "content".write(toFile: file, atomically: true, encoding: .utf8)
            }
            return stage
        }

        private func makeRow(_ label: String, on stage: Stage) async throws -> Row {
            let workspace = makeWorkspace(label, on: stage)
            let fileURL = try await createSavedWorkspace(workspace, in: stage.runtime, storage: stage.storage)
            try await switchWindow(stage.window, to: workspace.id)
            XCTAssertEqual(stage.window.promptManager.promptText, "First", "\(label): the editor at the start")
            return Row(label: label, stage: stage, workspace: workspace, fileURL: fileURL)
        }

        private func addUnshownWorkspace(on stage: Stage, firstTab: ComposeTabState? = nil) async throws -> WorkspaceModel {
            let workspace = makeWorkspace("Unshown", on: stage, firstTab: firstTab)
            _ = try await createSavedWorkspace(workspace, in: stage.runtime, storage: stage.storage)
            try await waitUntil("the window to list the workspace") {
                stage.window.workspaceManager.workspace(withID: workspace.id) != nil
            }
            return workspace
        }

        private func makeWorkspace(_ label: String, on stage: Stage, firstTab: ComposeTabState? = nil) -> WorkspaceModel {
            let first = firstTab ?? ComposeTabState(
                name: "One",
                selection: StoredSelection(selectedPaths: [stage.files[0]]),
                promptText: "First"
            )
            return WorkspaceModel(
                name: "\(label) \(UUID().uuidString)",
                repoPaths: [stage.root.path],
                composeTabs: [first, ComposeTabState(name: "Two", promptText: "Second")],
                activeComposeTabID: first.id
            )
        }

        /// Types and waits for both delayed reactions of the window. The tab gets the text first, and
        /// the workspace counts as changed once more a moment later.
        private func typeAndSettle(_ text: String, in row: Row) async throws {
            row.editor.promptText = text
            try await waitUntil("the tab to get \(text)") { row.storedTab(row.first)?.promptText == text }
            let version = row.manager.debugStateVersionForWorkspace(row.workspace.id)
            try await waitUntil("the later change of the version") {
                row.manager.debugStateVersionForWorkspace(row.workspace.id) != version
            }
        }

        /// Saves until nothing is left to save. A single save can give up, because typing moves the
        /// version twice more after a moment and a save retries only once.
        private func waitForACleanVersion(_ manager: WorkspaceManagerViewModel) async throws {
            try await waitUntil("a save with nothing left to do") {
                if case .notRequired = await manager.pollAndSaveStateWithOutcomeAsync() {
                    true
                } else {
                    false
                }
            }
        }

        private typealias Run = (connectionID: UUID, runID: UUID)

        /// Binds a connection to `tab` for a Context Builder run.
        private func bindRun(to tab: WorkspaceSelectionIdentity, in row: Row) throws -> Run {
            let run = Run(connectionID: UUID(), runID: UUID())
            try row.stage.window.mcpServer.bindTabForConnection(
                connectionID: run.connectionID,
                clientName: nil,
                tabID: tab.tabID,
                workspaceID: tab.workspaceID,
                windowID: row.stage.window.windowID,
                runID: run.runID,
                explicitlyBound: false
            )
            return run
        }

        private func context(of run: Run, in row: Row) -> MCPServerViewModel.TabContextSnapshot? {
            row.stage.window.mcpServer.tabContextByConnectionID[run.connectionID]
        }

        /// Ends a run, which writes its prompt to its tab. `prompt` is a result it wrote before.
        private func endRun(_ run: Run, prompt: String? = nil, in row: Row) async {
            let server = row.stage.window.mcpServer
            if let prompt {
                server.tabContextByConnectionID[run.connectionID]?.promptText = prompt
            }
            let result = await server.commitContextBuilderTabContext(
                connectionID: run.connectionID,
                expectedRunID: run.runID,
                authority: .init(ownsCommit: { true }, didWriteTab: { _ in })
            )
            XCTAssertEqual(result.outcome, .committed, row.label)
        }

        /// Returns after everything that was queued on the main run loop before this call.
        private func finishQueuedMainWork() async {
            await withCheckedContinuation { continuation in
                RunLoop.main.perform {
                    Task { @MainActor in continuation.resume() }
                }
            }
        }

        /// Saves, then compares the file's prompts by tab ID, and the editor.
        private func assertSaved(
            _ row: Row,
            first: String,
            second: String = "Second",
            editor: String,
            line: UInt = #line
        ) async throws {
            try await waitForACleanVersion(row.manager)
            let tabs = try savedWorkspace(at: row.fileURL).composeTabs
            let saved = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.promptText) })
            XCTAssertEqual(saved[row.first], first, "\(row.label): the first tab in the file", line: line)
            XCTAssertEqual(saved[row.second], second, "\(row.label): the second tab in the file", line: line)
            XCTAssertEqual(row.editor.promptText, editor, "\(row.label): the editor", line: line)
        }

        private func waitUntil(_ description: String, _ condition: @MainActor () async -> Bool) async throws {
            guard await MCPWindowTestSupport.waitUntil(timeout: .seconds(10), condition) else {
                throw MCPWindowTestSupport.FixtureError.readinessFailed("timed out waiting for \(description)")
            }
        }
    }
#endif
