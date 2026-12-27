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
                ("another window brings back saved text", { try await self.anotherWindowBringsBackSavedText($0) }),
                ("another window brings back a saving window's text", {
                    try await self.anotherWindowBringsBackSavedText($0, duringASave: true)
                }),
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

        func testQuitSavesTheLastEdit() async throws {
            let cases: [(label: String, quit: (Row) async throws -> Void)] = [
                ("typed in the same turn", quitInTheSameTurn),
                ("the quit comes before the window disappears", quitBeforeTheWindowDisappears),
                ("the window disappears before the quit", quitAfterTheWindowDisappeared),
                ("the close save gives up before the quit", quitAfterTheCloseSaveGaveUp)
            ]
            for (label, quit) in cases {
                try await runQuitRow(label) { row in
                    try await quit(row)
                    XCTAssertEqual(
                        try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText),
                        ["newest", "Second"],
                        "\(label): the file"
                    )
                    try await assertRelaunchShows("newest", after: row)
                }
            }
        }

        func testQuitLeavesAWorkspaceAloneThatTheTimerWouldSkip() async throws {
            try await runQuitRow("no edit since the last save") { row in
                try await typeAndSettle("saved", in: row)
                try await waitForACleanVersion(row.manager)
                try await assertQuitWritesNothing(row)
            }
            try await runQuitRow("two windows show the workspace") { row in
                let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                try await switchWindow(other, to: row.workspace.id)
                try await typeAndSettle("typed", in: row)
                try await assertQuitWritesNothing(row)
            }
        }

        func testABlockedSaveDoesNotHoldUpTheQuit() async throws {
            try await runQuitRow("a blocked save") { row in
                let (hold, quit) = try await quitDuringAHeldSave(row, limit: .milliseconds(200))
                let before = try storedBytes(of: row)
                let goesOn = expectation(description: "the quit goes on")
                Task {
                    await quit.value
                    goesOn.fulfill()
                }
                await fulfillment(of: [goesOn], timeout: 1)

                await hold.open()
                await finishSaves(in: row)
                XCTAssertEqual(try storedBytes(of: row), before, "a save the quit no longer waited for")
            }
        }

        /// The quit's wait ends as soon as all saves have, which can be long before its deadline.
        func testNoSaveStartsAfterTheQuitsWaitHasEndedEarly() async throws {
            let lateRequests: [(label: String, save: (Row) -> Void)] = [
                ("the timer", { $0.manager.test_firePollTimer() }),
                ("command S", { $0.manager.pollAndSaveState() }),
                ("a changed prompt selection", { $0.manager.updateSelectedMetaPromptIDs([UUID()]) })
            ]
            for (label, save) in lateRequests {
                try await runQuitRow(label) { row in
                    await startQuit().value
                    let before = try storedBytes(of: row)
                    row.editor.promptText = "late"
                    save(row)
                    await finishSaves(in: row)
                    XCTAssertEqual(try storedBytes(of: row), before, "\(label) after the quit went on")
                }
            }
        }

        /// A refresh can leave a working commit in the queue that no save is waiting for.
        func testTheEndOfTheQuitsWaitCancelsAQueuedWorkingCommit() async throws {
            try await runQuitRow("a queued commit without a save") { row in
                var changed = row.workspace
                changed.composeTabs[0].promptText = "queued"
                let before = try storedBytes(of: row)
                var hasWaited = false
                // This runs only once the call below waits for the commit it has queued.
                Task {
                    row.manager.cancelSavesLeftAtQuit()
                    hasWaited = true
                }
                await row.manager.debugPublishWorkingDocumentToDomainAuthority(changed)
                XCTAssertTrue(hasWaited, "no commit was queued")
                XCTAssertEqual(try storedBytes(of: row), before)
            }
        }

        /// The timer that cancels the saves at the deadline can be late when the main thread is busy.
        func testAWaitingSaveDoesNotStartAfterTheQuitsDeadline() async throws {
            try await runQuitRow("a save that waits past the deadline") { row in
                let (hold, quit) = try await quitDuringAHeldSave(row)
                let started = startedSaves(in: row)
                WindowStatesManager.shared.saveDeadline = .now
                await hold.open()
                await quit.value
                XCTAssertTrue(startedSaves(in: row) == started, "a save started after the deadline")
            }
        }

        /// A save that gives up runs once more only at quit and in a closing window. The other tests
        /// cover those two.
        func testASaveThatGaveUpIsNotRepeated() async throws {
            let command: (Row) -> Void = { $0.manager.pollAndSaveState() }
            let quit: (Row) -> Void = {
                WindowStatesManager.shared.setTerminatingForTesting(true)
                $0.manager.startTimerSave()
            }
            let cases: [(label: String, save: (Row) -> Void, duringLastAttempt: @MainActor (Row) async -> Void)] = [
                ("the window's timer runs", command, { _ in }),
                ("the window switches to another workspace", command, { row in
                    await self.holdAtTabLoad(in: row) {
                        await row.manager.switchWorkspace(to: self.makeWorkspace("Next", on: row.stage))
                    }
                }),
                ("the window refreshes", command, { row in
                    await self.holdAtTabLoad(in: row) { await row.manager.refreshWorkspace(soft: true, for: row.workspace) }
                }),
                ("the quit's deadline has passed", quit, { _ in WindowStatesManager.shared.saveDeadline = .now })
            ]
            for (label, save, duringLastAttempt) in cases {
                try await runQuitRow(label) { row in
                    var started: (attempts: Int, captures: Int)?
                    try await makeNextSaveGiveUp(in: row, textMoves: 0) {
                        await duringLastAttempt(row)
                        started = self.startedSaves(in: row)
                    }
                    save(row)
                    await row.manager.waitForSaves()
                    let atLastAttempt = try XCTUnwrap(started, "\(label): the last attempt")
                    XCTAssertTrue(startedSaves(in: row) == atLastAttempt, "\(label): the save was repeated")
                }
            }
        }

        /// A recovery after a failed agent start cancels the saves of its workspace, but one of them
        /// can already be writing.
        func testAClosingWindowWaitsForASaveThatARecoveryCanceled() async throws {
            try await runQuitRow("a recovery during a held save") { row in
                let manager = row.manager
                let hold = try await holdSave(in: row) { manager.pollAndSaveState() }
                let recovery = Task {
                    await manager.recoverProvisionalAgentAdmission(AgentProvisionalAdmissionIdentity(
                        recoveryID: UUID(),
                        workspaceID: row.workspace.id,
                        tabID: UUID(),
                        sessionID: UUID(),
                        replacementTabID: UUID()
                    ))
                }
                await finishQueuedMainWork()
                makeWindowDisappear(row.stage.window)
                var savesHaveEnded = false
                let teardownsWait = Task {
                    await manager.waitForSaves()
                    savesHaveEnded = true
                }
                await finishQueuedMainWork()
                XCTAssertFalse(savesHaveEnded, "the window's teardown doesn't wait for the running save")
                await hold.open()
                await teardownsWait.value
                _ = await recovery.value
            }
        }

        /// Each window reads the documents of all workspaces when another one is saved. That can bring
        /// it a write of its own that is older than the text typed since.
        func testASaveInAnotherWindowKeepsTheLastEdit() async throws {
            let save: (Row) -> Void = { $0.manager.test_firePollTimer() }
            let commit: (Row) -> Void = { row in
                Task { try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace)) }
            }
            let cases: [(label: String, write: (Row) -> Void, nextWrite: ((Row) -> Void)?)] = [
                ("during a save", save, nil),
                ("during a working commit", commit, nil),
                ("during a save, and the next write has begun", save, commit)
            ]
            for (label, write, nextWrite) in cases {
                try await runQuitRow(label) { try await typeWhileAnotherWindowSaves($0, during: write, before: nextWrite) }
            }
            // Both writes were meant to get the same revision, so the second one lands at a later one.
            for (label, saveLandsFirst) in [("after", true), ("before", false)] {
                try await runQuitRow("during a save, and the next write has landed \(label) it") {
                    try await typeWhileAnotherWindowSaves($0, during: save, before: commit, saveLandsFirst: saveLandsFirst)
                }
            }
        }

        private func typeWhileAnotherWindowSaves(
            _ row: Row,
            during startWrite: (Row) -> Void,
            before startNextWrite: ((Row) -> Void)?,
            saveLandsFirst: Bool? = nil
        ) async throws {
            var otherStage = row.stage
            let otherWindow = await makeDomainRuntimeWindow(on: row.stage.runtime)
            otherStage.window = otherWindow
            let other = try await makeRow("the other workspace", on: otherStage)
            try await typeAndSettle("other", in: other)
            try await typeAndSettle("held", in: row)
            let holds = [other.workspace.id: WindowRestoreHold(), row.workspace.id: WindowRestoreHold()]
            let nextWriteHold = WindowRestoreHold()
            addTeardownBlock {
                for hold in holds.values + [nextWriteHold] {
                    await hold.open()
                }
            }
            await row.stage.runtime.workspaceStore.testSetBeforeWorkingPersistence { workspaceID in
                guard let hold = holds[workspaceID] else { return }
                let isFirstWrite = await hold.workspaceID == nil
                await (isFirstWrite ? hold : nextWriteHold).enterAndWait(workspaceID: workspaceID)
            }
            startWrite(row)
            try await waitUntil("the first write to reach its hold") { await holds[row.workspace.id]?.workspaceID != nil }
            try await typeAndSettle("newest", in: row)
            // An event that comes before the held write brings nothing of it yet.
            _ = try await addUnshownWorkspace(on: row.stage)
            if let startNextWrite {
                startNextWrite(row)
                try await waitUntil("the next write to reach its hold") { await nextWriteHold.workspaceID != nil }
            }
            let newest = saveLandsFirst == nil ? "newest" : "typed during the next write"
            let fileHold = WindowRestoreHold()
            addTeardownBlock { await fileHold.open() }
            var landingHolds = [holds[row.workspace.id], nextWriteHold]
            if let saveLandsFirst {
                try await typeAndSettle(newest, in: row)
                let store = row.stage.runtime.workspaceStore
                await store.testSetBeforeSavedPersistence { workspaceID in
                    guard workspaceID == row.workspace.id else { return }
                    await fileHold.enterAndWait(workspaceID: workspaceID)
                }
                if !saveLandsFirst {
                    landingHolds.reverse()
                }
                // The window handles the first document before the second one lands.
                let revision = await store.canonicalWorkspaceSnapshot(row.workspace.id)?.revisions.workingRevision
                await landingHolds.removeFirst()?.open()
                try await waitUntil("the first write to land") {
                    if saveLandsFirst {
                        // It has to reach its file write before the next write overtakes it.
                        await fileHold.workspaceID != nil
                    } else {
                        await store.canonicalWorkspaceSnapshot(row.workspace.id)?.revisions.workingRevision != revision
                    }
                }
                _ = try await addUnshownWorkspace(on: row.stage)
            }

            other.manager.test_firePollTimer()
            try await waitUntil("the other save to reach its hold") { await holds[other.workspace.id]?.workspaceID != nil }
            if saveLandsFirst != nil {
                // This brings the last write too, before the window handles the other save's event.
                row.manager.reloadWorkspacesFromDisk()
            }
            writeWhileTheMainActorIsBusy([other, row], holds: [holds[other.workspace.id], landingHolds[0]])
            try await waitUntil("the window to get the other workspace's text") {
                row.manager.composeTab(for: other.identity(other.first))?.promptText == "other"
            }
            // The window handles the events in order, so it has handled all of the writes after this.
            _ = try await addUnshownWorkspace(on: row.stage)
            XCTAssertEqual(row.storedTab(row.first)?.promptText, newest, "\(row.label): the tab after the other save")
            await nextWriteHold.open()
            if saveLandsFirst != nil {
                // When the save landed first, the runtime now replays its document at a third revision.
                await fileHold.open()
                await finishSaves(in: row)
                _ = try await addUnshownWorkspace(on: row.stage)
                XCTAssertEqual(row.storedTab(row.first)?.promptText, newest, "\(row.label): the tab after the save's file write")
                XCTAssertEqual(row.editor.promptText, newest, "\(row.label): the editor after the save's file write")
            } else if startNextWrite != nil {
                // Two writes that overlap in the runtime can make the save at quit fail with a conflict.
                return
            }
            await startQuit().value

            XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs[0].promptText, newest, "\(row.label): the file")
            let window = try await assertRelaunchShows(newest, after: row)
            try await switchWindow(window, to: other.workspace.id)
            XCTAssertEqual(window.promptManager.promptText, "other", "\(row.label): the other workspace after a relaunch")
        }

        /// The runtime keeps the document of a save that fails before it writes the file. The window can
        /// get that document back after newer text was typed.
        func testAFailedSaveDoesNotBringItsTextBack() async throws {
            try await runQuitRow("a save that ends before it writes the file") { row in
                let window = try XCTUnwrap(row.stage.window)
                window.stopDomainWorkspacePresentationBridgeForTesting()
                let hold = try await holdSave(in: row) { row.manager.test_firePollTimer() }
                row.manager.cancelSavesLeftAtQuit()
                await hold.open()
                await finishSaves(in: row)
                try await typeAndSettle("newest", in: row)
                // A new bridge hasn't handled any document yet, so it brings them all.
                let bridge = DomainWorkspacePresentationBridge(
                    workspaceManager: row.manager,
                    client: .init(store: row.stage.runtime.workspaceStore, windowID: window.windowID)
                )
                bridge.start()
                await bridge.awaitInitialProjection()
                bridge.stop()
                XCTAssertEqual(row.storedTab(row.first)?.promptText, "newest")
            }
        }

        /// The runtime sends a new workspace back to the window that created it, possibly after text was
        /// typed there.
        func testANewWorkspaceKeepsTextTypedBeforeItIsCreated() async throws {
            try await runQuitRow("a new workspace") { row in
                let created = row.manager.createWorkspace(name: "Created", repoPaths: [])
                var tab = try XCTUnwrap(created.composeTabs.first)
                tab.promptText = "typed"
                XCTAssertTrue(row.manager.updateComposeTabStoredOnly(tab, inWorkspaceID: created.id))
                try await waitUntil("the runtime to create it") {
                    await row.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id) != nil
                }
                // The window handles the events in order.
                _ = try await addUnshownWorkspace(on: row.stage)
                let identity = WorkspaceSelectionIdentity(workspaceID: created.id, tabID: tab.id)
                XCTAssertEqual(row.manager.composeTab(for: identity)?.promptText, "typed")
            }
        }

        func testAWindowForgetsItsOlderWrites() async throws {
            try await runQuitRow("several saves") { row in
                let remembered = { row.manager.sentDocuments.filter { $0.workspaceID == row.workspace.id }.count }
                let save = { (text: String) in
                    try await self.typeAndSettle(text, in: row)
                    try await self.waitForACleanVersion(row.manager)
                }
                try await save("one")
                try await typeAndSettle("committed", in: row)
                try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace))
                try await save("two")
                try await waitUntil("the window to handle its own events") { remembered() == 1 }

                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                try await save("three")
                try await save("four")
                row.manager.reloadWorkspacesFromDisk()
                try await waitUntil("a projection to make up for the missed events") { remembered() == 1 }

                var unencodable = row.workspace
                unencodable.dateModified = Date(timeIntervalSinceReferenceDate: .nan)
                await row.manager.debugPublishWorkingDocumentToDomainAuthority(unencodable)
                XCTAssertEqual(remembered(), 1, "after a write that can't be encoded")
            }
        }

        /// Another client can create a deleted workspace again with its old ID. The revisions then start
        /// again below the ones this window knew.
        func testAWindowForgetsTheFinishedWritesOfADeletedWorkspace() async throws {
            try await runQuitRow("a workspace that is created again") { row in
                let store = row.stage.runtime.workspaceStore
                let other = otherWriter(on: row.stage.runtime)
                try await typeAndSettle("typed", in: row)
                try await waitForACleanVersion(row.manager)
                let snapshot = await store.canonicalWorkspaceSnapshot(row.workspace.id)
                let sent = try XCTUnwrap(snapshot?.document)
                let hold = try await holdSave(in: row, beforeItsJournalWrite: true) { row.manager.test_firePollTimer() }
                _ = await other.delete(workspaceID: sent.workspaceID, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                try await waitUntil("the window to drop the workspace") {
                    row.manager.workspace(withID: sent.workspaceID) == nil
                }
                let remembered = row.manager.sentDocuments.filter { $0.workspaceID == sent.workspaceID }
                XCTAssertEqual(remembered.count, 1, "only the write that is under way")
                await hold.open()
                await row.manager.waitForSaves()

                var changed = row.workspace
                changed.composeTabs[0].promptText = "created again"
                _ = try await other.create(changed, fileURL: row.fileURL)
                try await waitUntil("the window to list it again") {
                    row.storedTab(row.first)?.promptText == "created again"
                }
                _ = await store.execute(.init(
                    operationID: UUID(),
                    origin: .appPresentation(windowID: other.windowID),
                    command: .replaceWorkingDocument(sent)
                ))
                try await waitUntil("the window to take the outside text") {
                    row.storedTab(row.first)?.promptText == "typed"
                }
            }
        }

        func testACloseSaveLeavesNewerTextFromAnotherWindowAlone() async throws {
            try await runQuitRow("another window saves first") { row in
                var newer = row.workspace
                newer.composeTabs[1].promptText = "newer"
                let other = otherWriter(on: row.stage.runtime)
                // The other window's commit doesn't reach this one before it saves.
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { [newer] workspaceID, fileURL, _ in
                    guard workspaceID == newer.id else { return }
                    // Only once, or a repeat would meet another conflict.
                    await row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                    _ = try? await other.save(newer, fileURL: fileURL, expectedWorkspaceRevision: nil, expectedContentDigest: nil)
                }
                row.editor.promptText = "typed"
                makeWindowDisappear(row.stage.window)
                await row.manager.waitForSaves()
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["First", "newer"])
            }
        }

        /// A write that overtakes a running save can make that save bring its older text back.
        func testSavesOfOneWorkspaceRunInOrder() async throws {
            let timer: (Row) -> Void = { $0.manager.test_firePollTimer() }
            let command: (Row) -> Void = { $0.manager.pollAndSaveState() }
            for (label, first, second) in [("the timer, then command S", timer, command), ("command S, then the timer", command, timer)] {
                try await runQuitRow(label) { row in
                    let hold = try await holdSave(in: row) { first(row) }
                    try await typeAndSettle("newest", in: row)
                    try await assertNoWriteDuringHold(row) { second(row) }
                    let started = startedSaves(in: row)
                    await hold.open()
                    await row.manager.waitForSaves()
                    let skipsTheSecond = label == "command S, then the timer"
                    XCTAssertEqual(startedSaves(in: row) == started, skipsTheSecond, "\(label): the second save after the hold")
                    await startQuit().value
                    try await assertRelaunchShows("newest", after: row)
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

        private func anotherWindowBringsBackSavedText(_ row: Row, duringASave: Bool = false) async throws {
            try await typeAndSettle("typed", in: row)
            try await waitForACleanVersion(row.manager)
            // The save is canceled before it reaches the runtime's document.
            let hold = try await holdSave(in: row, beforeItsJournalWrite: true) { row.manager.test_firePollTimer() }
            let cancelTheSave = {
                row.manager.cancelSavesLeftAtQuit()
                await hold.open()
                await self.finishSaves(in: row)
            }
            if !duringASave {
                await cancelTheSave()
            }
            // The text comes back in the second tab. In the first, a copy of the editor's text would hide
            // that this window ignored it.
            for (index, text) in [(0, "newer"), (1, "newer"), (1, "Second")] {
                var changed = try XCTUnwrap(row.manager.workspace(withID: row.workspace.id))
                changed.composeTabs[index].promptText = text
                _ = try await otherWriter(on: row.stage.runtime).save(
                    changed,
                    fileURL: row.fileURL,
                    expectedWorkspaceRevision: nil,
                    expectedContentDigest: nil
                )
                try await waitUntil("this window's tab \(index + 1) to get \(text)") {
                    row.manager.workspace(withID: row.workspace.id)?.composeTabs[index].promptText == text
                }
            }
            if duringASave {
                await cancelTheSave()
            }
            row.manager.markWorkspaceDirty()
            try await assertSaved(row, first: "newer", editor: "newer")
            await row.editor.switchComposeTab(row.second)
            XCTAssertEqual(row.editor.promptText, "Second", "\(row.label): the editor on the second tab")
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

        private func quitInTheSameTurn(_ row: Row) async throws {
            try await makeNextSaveGiveUp(in: row, textMoves: 3)
            row.editor.promptText = "newest"
            await startQuit().value
        }

        private func quitBeforeTheWindowDisappears(_ row: Row) async throws {
            let hold = try await holdSave(in: row) { row.manager.test_firePollTimer() }
            row.editor.promptText = "newest"
            row.stage.window.beginClose()
            var quit: Task<Void, Never>?
            try await assertNoWriteDuringHold(row) {
                quit = await startQuit()
                // Checked at once, because the token count copies the text into the tab a moment later.
                XCTAssertEqual(row.storedTab(row.first)?.promptText, "newest", "\(row.label): the tab when the quit starts")
            }
            await hold.open()
            await quit?.value
        }

        private func quitAfterTheWindowDisappeared(_ row: Row) async throws {
            let hold = try await holdSave(in: row) { row.manager.test_firePollTimer() }
            row.editor.promptText = "newest"
            makeWindowDisappear(row.stage.window)
            // Only its teardown holds the window now.
            let isGone = await MCPWindowTestSupport.waitUntil(timeout: .seconds(1)) { row.stage.window == nil }
            XCTAssertFalse(isGone, "\(row.label): the window is gone before its saves have ended")
            let quit = await startQuit()
            await hold.open()
            await quit.value
        }

        private func quitAfterTheCloseSaveGaveUp(_ row: Row) async throws {
            // Closing removes the first of the text's two later moves.
            try await makeNextSaveGiveUp(in: row, textMoves: 2)
            row.editor.promptText = "newest"
            makeWindowDisappear(row.stage.window)
            await row.manager.waitForSaves()
            await startQuit().value
        }

        // MARK: - Fixture

        /// The window that all rows of a test share.
        private struct Stage {
            /// The window list keeps it alive while it is open.
            weak var window: WindowState!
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

        /// Types and waits for both delayed reactions of the window. An edit moves the version three
        /// times: when the tab gets the text, after 120 ms and after 400 ms. Opening a workspace moves
        /// it too, so this also waits as long as the window does for its last reaction.
        private func typeAndSettle(_ text: String, in row: Row) async throws {
            let version = row.manager.debugStateVersionForWorkspace(row.workspace.id)
            var lastReactionIsDue = false
            let subscription = row.editor.$promptText.dropFirst()
                .debounce(for: .seconds(0.4), scheduler: RunLoop.main)
                .sink { _ in lastReactionIsDue = true }
            defer { subscription.cancel() }
            row.editor.promptText = text
            try await waitUntil("the tab to get \(text) and the version to settle") {
                lastReactionIsDue && row.storedTab(row.first)?.promptText == text
                    && row.manager.debugStateVersionForWorkspace(row.workspace.id) >= version + 3
            }
            await finishQueuedMainWork()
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

        // MARK: - Quit

        /// Runs `body` with a new window on a new runtime, and ends the quit it started.
        private func runQuitRow(_ label: String, _ body: (Row) async throws -> Void) async throws {
            defer { WindowStatesManager.shared.setTerminatingForTesting(false) }
            do {
                try await body(makeRow(label, on: makeStage()))
            } catch {
                XCTFail("\(label): \(error)")
            }
        }

        /// Starts the quit steps up to the save, and returns when they wait for it.
        private func startQuit(limit: Duration = .seconds(30)) async -> Task<Void, Never> {
            WindowStatesManager.shared.signalTermination()
            let quit = Task { await WindowStatesManager.shared.saveWorkspacesBeforeShutdown(limit: limit) }
            await finishQueuedMainWork()
            return quit
        }

        /// Starts a quit that waits for a held save, with newer text in the editor.
        private func quitDuringAHeldSave(_ row: Row, limit: Duration = .seconds(30)) async throws -> (WindowRestoreHold, Task<Void, Never>) {
            let hold = try await holdSave(in: row, beforeItsJournalWrite: true) { row.manager.test_firePollTimer() }
            row.editor.promptText = "newest"
            return await (hold, startQuit(limit: limit))
        }

        /// The steps of `WindowContentView` for a window that disappears.
        private func makeWindowDisappear(_ window: WindowState) {
            window.beginClose()
            window.workspaceManager.pollAndSaveState()
            WindowStatesManager.shared.unregisterWindowState(window)
            Task { await window.tearDown() }
        }

        /// Saves a first edit with `start` and holds that save after the runtime has taken its revision.
        private func holdSave(
            in row: Row,
            beforeItsJournalWrite: Bool = false,
            start: () -> Void
        ) async throws -> WindowRestoreHold {
            try await typeAndSettle("held", in: row)
            await row.manager.waitForSaves()
            let hold = WindowRestoreHold()
            addTeardownBlock { await hold.open() }
            let workspaceID = row.workspace.id
            let enterHold: @Sendable (UUID) async -> Void = { savedID in
                guard savedID == workspaceID else { return }
                await hold.enterAndWait(workspaceID: savedID)
            }
            let store = row.stage.runtime.workspaceStore
            if beforeItsJournalWrite {
                await store.testSetBeforeWorkingPersistence(enterHold)
            } else {
                await store.testSetBeforeSavedPersistence(enterHold)
            }
            start()
            try await waitUntil("the save to reach its hold") { await hold.workspaceID != nil }
            return hold
        }

        /// Moves the version in both attempts of the next save, which then gives up. The moves that the
        /// typed text makes itself are over by then, so they can't meet the repeat.
        private func makeNextSaveGiveUp(
            in row: Row,
            textMoves: Int,
            duringLastAttempt: @escaping @MainActor () async -> Void = {}
        ) async throws {
            // Opening the workspace moves the version too.
            try await typeAndSettle("settled", in: row)
            let version = row.manager.debugStateVersionForWorkspace(row.workspace.id)
            row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, remainingRetryCount in
                guard workspaceID == row.workspace.id else { return }
                await row.manager.markWorkspaceDirty()
                guard remainingRetryCount == 0 else { return }
                await row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                let textHasSettled = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) {
                    row.manager.debugStateVersionForWorkspace(workspaceID) >= version + 2 + textMoves
                }
                XCTAssertTrue(textHasSettled, "\(row.label): the version's moves during the last attempt")
                await duringLastAttempt()
            }
        }

        /// Starts `action` and holds it where it loads a tab until the test ends.
        private func holdAtTabLoad(in row: Row, _ action: @escaping @MainActor () async -> Void) async {
            let hold = WindowRestoreHold()
            row.manager.setComposeTabFastStateDidApplyHandlerForTesting { await hold.enterAndWait(workspaceID: $0) }
            let running = Task { await action() }
            addTeardownBlock {
                await hold.open()
                await running.value
            }
            let isHeld = await MCPWindowTestSupport.waitUntil(timeout: .seconds(10)) { await hold.workspaceID != nil }
            XCTAssertTrue(isHeld, "\(row.label): the tab load")
        }

        /// The preparations and captures of the workspace's saves so far. Every save that starts adds one.
        private func startedSaves(in row: Row) -> (attempts: Int, captures: Int) {
            let counts = row.manager.workspaceSaveDiagnosticsForTesting(workspaceID: row.workspace.id)
            return (counts.attemptCount, counts.capturePublicationCount)
        }

        /// Releases the held journal writes of `rows` one after another. No window can react before all
        /// are done, so the first event already finds every write in the runtime.
        private func writeWhileTheMainActorIsBusy(_ rows: [Row], holds: [WindowRestoreHold?]) {
            let store = rows[0].stage.runtime.workspaceStore
            let workspaceIDs = rows.map(\.workspace.id)
            let finished = DispatchSemaphore(value: 0)
            let writes = Task.detached {
                for (workspaceID, hold) in zip(workspaceIDs, holds) {
                    let before = await store.canonicalWorkspaceSnapshot(workspaceID)?.revisions.workingRevision
                    await hold?.open()
                    while await store.canonicalWorkspaceSnapshot(workspaceID)?.revisions.workingRevision == before {
                        try await Task.sleep(for: .milliseconds(2))
                    }
                }
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "the held writes")
            writes.cancel()
        }

        private func finishSaves(in row: Row) async {
            await row.manager.waitForSaves()
            await row.manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: row.workspace.id)
        }

        /// The workspace's file and its journal.
        private func storedBytes(of row: Row) throws -> [Data] {
            let files = FileManager.default.enumerator(at: row.stage.storage, includingPropertiesForKeys: nil)
            let journalURL = try XCTUnwrap(files?.lazy.compactMap { $0 as? URL }.first {
                $0.pathComponents.suffix(2) == ["working-journals", "\(row.workspace.id.uuidString).json"]
            }, "\(row.label): the journal")
            return try [row.fileURL, journalURL].map { try Data(contentsOf: $0) }
        }

        /// Requests a save while another one is held. It must not start yet, and the working commit that
        /// was queued for it must have ended without a write.
        private func assertNoWriteDuringHold(_ row: Row, _ request: () async -> Void) async throws {
            let before = try storedBytes(of: row)
            let attempts = startedSaves(in: row).attempts
            await request()
            await row.manager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: row.workspace.id)
            await finishQueuedMainWork()
            XCTAssertEqual(startedSaves(in: row).attempts, attempts, "\(row.label): a save during the first one")
            XCTAssertEqual(try storedBytes(of: row), before, "\(row.label): a write during the first save")
        }

        private func assertQuitWritesNothing(_ row: Row) async throws {
            let before = try storedBytes(of: row)
            await startQuit().value
            await finishSaves(in: row)
            XCTAssertEqual(try storedBytes(of: row), before, row.label)
        }

        @discardableResult
        private func assertRelaunchShows(_ prompt: String, after row: Row) async throws -> WindowState {
            WindowStatesManager.shared.setTerminatingForTesting(false)
            _ = await row.stage.runtime.shutdown()
            let window = try await makeDomainRuntimeWindow(on: startDomainRuntime(on: row.stage.storage))
            try await switchWindow(window, to: row.workspace.id)
            XCTAssertEqual(window.promptManager.promptText, prompt, "\(row.label): the editor after a relaunch")
            return window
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
