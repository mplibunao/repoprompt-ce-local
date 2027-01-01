import Combine
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import SwiftUI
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
            // The timer leaves the file to a save that somebody asks for. The journal still gets the edit.
            try await runQuitRow("two windows show the workspace") { row in
                let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                try await switchWindow(other, to: row.workspace.id)
                try await typeAndSettle("typed", in: row)
                let file = try Data(contentsOf: row.fileURL)
                await startQuit().value
                XCTAssertEqual(try Data(contentsOf: row.fileURL), file, "\(row.label): the file")
                try await assertRelaunchShows("typed", after: row)
            }
        }

        /// The timer and a quit save only the shown workspace. An agent can write to a tab of another one, and
        /// two windows can both have edits for it.
        func testAQuitKeepsEditsInWorkspacesThatAreNotShown() async throws {
            try await runQuitRow("workspaces that aren't shown") { shown in
                let other = await makeDomainRuntimeWindow(on: shown.stage.runtime)
                var rows: [Row] = []
                for label in ["edited in both windows", "edited during an agent start", "not edited"] {
                    let workspace = try await addUnshownWorkspace(on: shown.stage)
                    try await waitUntil("the other window to list it") { other.workspaceManager.workspace(withID: workspace.id) != nil }
                    let fileURL = try await runtimeWorkspace(workspace.id, in: shown.stage.runtime).snapshot.document.fileURL
                    rows.append(Row(label: label, stage: shown.stage, workspace: workspace, fileURL: fileURL))
                }
                store("here", in: rows[0].first, of: rows[0])
                store("there", in: rows[0].second, of: rows[0], by: other)
                store("too late", in: rows[1].first, of: rows[1])
                let untouched = try [storedBytes(of: rows[1]), storedBytes(of: rows[2])]

                let start = try await holdAgentStart(in: rows[1].workspace.id, of: other)
                await startQuit(limit: .seconds(1)).value
                await start.open()
                await finishQueuedMainWork()

                let journal = try await runtimeWorkspace(rows[0].workspace.id, in: shown.stage.runtime).model
                XCTAssertEqual(journal.composeTabs.map(\.promptText), ["here", "there"], rows[0].label)
                XCTAssertEqual(try [storedBytes(of: rows[1]), storedBytes(of: rows[2])], untouched, "the other two")
                try await assertRelaunchShows("here", after: rows[0])
            }
        }

        /// The save of the window that shows the workspace and the other window's edit start from the same version.
        func testAQuitKeepsTheEditsOfTwoWindowsInOneWorkspace() async throws {
            try await runQuitRow("shown in one window, edited in another") { row in
                let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                try await waitUntil("the other window to list it") { other.workspaceManager.workspace(withID: row.workspace.id) != nil }
                try await typeAndSettle("here", in: row)
                store("there", in: row.second, of: row, by: other)
                // Without the wait, both writes begin before the first one is in the journal, and the save's lands first.
                let before = try storedBytes(of: row)
                let writes = WriteCount()
                await row.stage.runtime.workspaceStore.testSetBeforeWorkingPersistence { [workspaceID = row.workspace.id] writtenID in
                    guard writtenID == workspaceID else { return }
                    let isFirst = await writes.next() == 1
                    _ = await MCPWindowTestSupport.waitUntil(timeout: .milliseconds(300)) {
                        await isFirst ? writes.count > 1 : (try? self.storedBytes(of: row)) != before
                    }
                }
                await startQuit().value

                let journal = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                XCTAssertEqual(journal.composeTabs.map(\.promptText), ["here", "there"], row.label)
                try await assertRelaunchShows("here", after: row)
            }
        }

        /// When the quit starts, the window has what the journal has. The save that still runs changes the journal.
        func testAQuitKeepsTextTakenBackDuringASave() async throws {
            try await runQuitRow("text taken back during a save") { row in
                // The quit runs no save of its own for a workspace that two windows show.
                let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                try await switchWindow(other, to: row.workspace.id)
                // Opening the workspace changes it too, and then the quit has something to keep anyway.
                try await waitUntil("the window to link a chat") { row.storedTab(row.first)?.activeChatSessionID != nil }
                try await waitForACleanVersion(row.manager)
                let hold = try await holdSave(in: row, beforeItsJournalWrite: true) { row.manager.saveWorkspaceManually() }
                row.editor.promptText = "First"
                let quit = await startQuit()
                await hold.open()
                await quit.value
                try await assertRelaunchShows("First", after: row)
            }
        }

        func testAQuitAndACloseKeepWhatAnAgentWritesUntilItHasStopped() async throws {
            let quit: () async -> Void = {
                WindowStatesManager.shared.signalTermination()
                await WindowStatesManager.shared.saveAndStopForTermination()
            }
            let cases: [(label: String, stop: (WindowState) async -> Void)] = [
                ("a quit", { _ in await quit() }),
                ("a quit while the window closes", {
                    self.makeWindowDisappear($0)
                    await quit()
                }),
                ("a window that closes", { await self.makeWindowDisappear($0).value })
            ]
            for (label, stop) in cases {
                try await runQuitRow(label) { shown in
                    let workspace = try await addUnshownWorkspace(on: shown.stage)
                    let fileURL = try await runtimeWorkspace(workspace.id, in: shown.stage.runtime).snapshot.document.fileURL
                    let row = Row(label: label, stage: shown.stage, workspace: workspace, fileURL: fileURL)
                    var isWritten = false
                    let session = AgentTabSession(tabID: UUID())
                    session.provider = AgentThatWritesWhenItIsStopped {
                        self.store("late", in: row.first, of: row)
                        isWritten = true
                    }
                    shown.stage.window.agentModeViewModel.test_installLiveSession(session)
                    await stop(shown.stage.window)
                    XCTAssertTrue(isWritten, "\(label): the agent wrote nothing")
                    try await assertRelaunchShows("late", after: row)
                }
            }
        }

        /// The editor of the Context Builder instructions keeps typed text for half a second, or until its window says
        /// that it saves. A subscription stands in for the editor.
        func testAQuitAndASwitchAskTheEditorsForTheirText() async throws {
            let quit: (Row) async throws -> Void = { _ in await self.startQuit().value }
            let switchAway: (Row) async throws -> Void = {
                let target = try await self.addUnshownWorkspace(on: $0.stage)
                try await self.switchWindow($0.stage.window, to: target.id)
            }
            for (label, isShared, leave) in [
                ("a quit without edits", false, quit),
                ("a quit with a workspace that two windows show", true, quit),
                ("a switch without edits", false, switchAway)
            ] {
                try await runQuitRow(label) { row in
                    if isShared {
                        let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                        try await switchWindow(other, to: row.workspace.id)
                    }
                    try await waitForACleanVersion(row.manager)
                    row.editor.typeInstructions("typed", in: row.identity(row.first))
                    try await leave(row)
                    let journal = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                    XCTAssertEqual(journal.composeTabs[0].contextBuilder.instructions, "typed", label)
                }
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
            // Both writes of this window name the same revision, so the runtime refuses the one that comes later.
            let cases: [(label: String, write: (Row) -> Void, nextWrite: ((Row) -> Void)?, nextLandsFirst: Bool)] = [
                ("during a save", save, nil, false),
                ("during a working commit", commit, nil, false),
                ("during a save, and the next write lands after it", save, commit, false),
                ("during a save, and the next write lands before it", save, commit, true)
            ]
            for (label, write, nextWrite, nextLandsFirst) in cases {
                try await runQuitRow(label) {
                    try await typeWhileAnotherWindowSaves($0, during: write, before: nextWrite, nextLandsFirst: nextLandsFirst)
                }
            }
        }

        private func typeWhileAnotherWindowSaves(
            _ row: Row,
            during startWrite: (Row) -> Void,
            before startNextWrite: ((Row) -> Void)?,
            nextLandsFirst: Bool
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

            other.manager.test_firePollTimer()
            try await waitUntil("the other save to reach its hold") { await holds[other.workspace.id]?.workspaceID != nil }
            let writes = nextLandsFirst ? [nextWriteHold, holds[row.workspace.id]] : [holds[row.workspace.id], nextWriteHold]
            writeWhileTheMainActorIsBusy([other, row], holds: [holds[other.workspace.id], writes[0]])
            try await waitUntil("the window to get the other workspace's text") {
                row.manager.composeTab(for: other.identity(other.first))?.promptText == "other"
            }
            // The window handles the events in order, so it has handled all of the writes after this.
            _ = try await addUnshownWorkspace(on: row.stage)
            XCTAssertEqual(row.storedTab(row.first)?.promptText, "newest", "\(row.label): the tab after the other save")
            await writes[1]?.open()
            await finishSaves(in: row)
            _ = try await addUnshownWorkspace(on: row.stage)
            XCTAssertEqual(row.storedTab(row.first)?.promptText, "newest", "\(row.label): the tab after its own writes")
            XCTAssertEqual(row.editor.promptText, "newest", "\(row.label): the editor after its own writes")
            await startQuit().value

            XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs[0].promptText, "newest", "\(row.label): the file")
            let window = try await assertRelaunchShows("newest", after: row)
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

        /// The runtime's list doesn't have a new workspace until its first save is done.
        func testANewWorkspaceStaysWhenAnotherChangeArrivesDuringItsCreation() async throws {
            try await runQuitRow("a change during a creation") { row in
                let older = await row.stage.runtime.workspaceStore.snapshot()
                let created = row.manager.createWorkspace(name: "Created", repoPaths: [])
                try show(older, in: row)
                XCTAssertNotNil(row.manager.workspace(withID: created.id))
                try await waitUntil("its file") {
                    (try? savedWorkspace(at: row.manager.workspaceFileURL(for: created)))?.id == created.id
                }
            }
        }

        /// An open command can turn a workspace into a temporary one, also while it's being created.
        func testANewWorkspaceThatBecomesTemporaryIsListedOnce() async throws {
            try await runQuitRow("a new temporary workspace") { row in
                let older = await row.stage.runtime.workspaceStore.snapshot()
                let created = row.manager.createWorkspace(name: "Created", repoPaths: [])
                let index = try XCTUnwrap(row.manager.workspaces.firstIndex { $0.id == created.id })
                row.manager.workspaces[index].isEphemeral = true
                try show(older, in: row)
                XCTAssertEqual(row.manager.workspaces.filter { $0.id == created.id }.count, 1)
            }
        }

        func testAWorkspaceThatCouldNotBeCreatedLeavesTheListWithTheNextChange() async throws {
            try await runQuitRow("a failed creation") { row in
                let created = row.manager.createWorkspace(name: "Created", repoPaths: [])
                // The creation starts after this turn. A file where its folder belongs makes it fail.
                let folder = row.manager.workspaceDirectory(for: created)
                try "in the way".write(to: folder, atomically: true, encoding: .utf8)
                try await waitUntil("the error") { row.manager.domainWorkspaceAuthorityIssue?.workspaceID == created.id }

                // Now nothing is in the way of a later save, and another error has replaced the one of the creation.
                try FileManager.default.removeItem(at: folder)
                row.manager.reportDomainProjectionFailure(CocoaError(.coderReadCorrupt))
                var tab = try XCTUnwrap(created.composeTabs.first)
                tab.promptText = "typed"
                XCTAssertTrue(row.manager.updateComposeTabStoredOnly(tab, inWorkspaceID: created.id))
                let outcome = await row.manager.pollAndSaveStateWithOutcomeAsync(workspaceID: created.id)
                XCTAssertEqual(outcome.normalizedFailureCategory, .workspaceChanged)
                let found = await row.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id)
                XCTAssertNil(found, "the runtime after a later save")

                _ = try await addUnshownWorkspace(on: row.stage)
                XCTAssertNil(row.manager.workspace(withID: created.id))
            }
        }

        /// The file keeps its place when a workspace gets another name. The window learns that place from the
        /// projection of the workspace it has created.
        func testAWorkspaceCreatedHereCanBeRenamed() async throws {
            try await runQuitRow("a rename after a creation") { row in
                let created = row.manager.createWorkspace(name: "Created", repoPaths: [])
                try await waitUntil("the runtime to create it") {
                    await row.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id) != nil
                }
                let snapshot = await row.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(created.id)
                let fileURL = try XCTUnwrap(snapshot).document.fileURL
                // The window handles the events in order, so it has handled the creation when it forgets the first save.
                for text in ["one", "two"] {
                    store(text, in: row.second, of: row)
                    try await waitForACleanVersion(row.manager)
                }
                try await waitUntil("the window to handle its own events") {
                    row.manager.sentDocuments.filter { $0.workspaceID == row.workspace.id }.count == 1
                }
                row.manager.renameWorkspace(created, newName: "Renamed")
                try await waitUntil("the new name in the file") {
                    (try? savedWorkspace(at: fileURL))?.name == "Renamed"
                }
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
                XCTAssertFalse(row.manager.sentDocuments.contains { $0.workspaceID == sent.workspaceID })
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

        /// Another window saves first, so the runtime refuses this window's save. The file keeps the other
        /// window's text, and the journal gets both.
        func testTheEditsOfARefusedSaveAreKept() async throws {
            let cases: [(label: String, leave: (Row, _ target: WorkspaceModel) async throws -> Void)] = [
                ("a switch", { try await self.switchWindow($0.stage.window, to: $1.id) }),
                ("a window that disappears", { row, _ in
                    let window: WindowState = row.stage.window
                    self.makeWindowDisappear(window)
                    await window.tearDown()
                }),
                ("a quit", { _, _ in await self.startQuit().value })
            ]
            for (label, leave) in cases {
                try await runQuitRow(label) { row in
                    let target = try await addUnshownWorkspace(on: row.stage)
                    refuseNextSave(in: row)
                    row.editor.promptText = "typed"
                    try await leave(row, target)
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["First", "newer"], "\(label): the file")
                    let journal = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                    XCTAssertEqual(journal.composeTabs.map(\.promptText), ["typed", "newer"], "\(label): the journal")
                    try await assertRelaunchShows("typed", after: row)
                }
            }
        }

        /// An agent start compares the workspace before and after its own steps, so nothing may be written in
        /// between. What this window has when the start is over counts.
        func testARefusedSwitchWaitsForAnAgentStartInAnotherWindow() async throws {
            for takesItBack in [false, true] {
                try await runQuitRow(takesItBack ? "text taken back during the wait" : "an agent start") { row in
                    let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                    let target = try await addUnshownWorkspace(on: row.stage)
                    let start = try await holdAgentStart(in: row.workspace.id, of: other)
                    refuseNextSave(in: row)
                    store("typed", in: row.first, of: row)
                    let isWaiting = expectation(description: "\(row.label): the switch waits")
                    WorkspaceAgentAdmissionCoordinator.shared.setEventObserverForTesting { event in
                        if event.kind == .queued {
                            isWaiting.fulfill()
                        }
                    }
                    defer { WorkspaceAgentAdmissionCoordinator.shared.setEventObserverForTesting(nil) }
                    let switching = Task { try await self.switchWindow(row.stage.window, to: target.id) }
                    await fulfillment(of: [isWaiting], timeout: 5)
                    let during = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                    XCTAssertEqual(during.composeTabs.map(\.promptText), ["First", "newer"], "\(row.label): during the start")
                    if takesItBack {
                        store("First", in: row.first, of: row)
                    }
                    await start.open()
                    try await switching.value
                    let after = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                    XCTAssertEqual(after.composeTabs.map(\.promptText), [takesItBack ? "First" : "typed", "newer"], row.label)
                }
            }
        }

        /// The window changes a workspace by itself when it opens it: it links a new chat, selects the default presets
        /// and records the open folders.
        func testAWorkspaceThatNobodyEditedCanBeLeftWhenNothingCanBeWritten() async throws {
            try await runQuitRow("no edit") { row in
                let opened = try await addUnshownWorkspace(on: row.stage)
                func waitForTheChat(in workspaceID: UUID) async throws {
                    try await waitUntil("the window to finish opening the workspace") {
                        row.manager.workspace(withID: workspaceID)?.composeTabs.first?.activeChatSessionID != nil
                    }
                }
                try await waitForTheChat(in: row.workspace.id)
                try await waitForACleanVersion(row.manager)
                try setJournalFolder(of: row, isWritable: false)
                defer { try? setJournalFolder(of: row, isWritable: true) }
                try await switchWindow(row.stage.window, to: opened.id)
                try await waitForTheChat(in: opened.id)
                try await switchWindow(row.stage.window, to: row.workspace.id)
            }
        }

        func testADamagedJournalWarnsBeforeASaveAndUntilRecovery() async throws {
            let (row, goodJournal, stored) = try await reopenWithADamagedJournal(warningDelay: .zero)
            let manager = row.manager
            await manager.test_pendingReadOnlyWarningTask?.value
            let warning = "\(row.workspace.name) is read-only. New text won't be saved. Copy it before you close this window or quit."
            XCTAssertEqual(manager.readOnlyWorkspaceWarning, warning)
            XCTAssertEqual(row.editor.promptText, "First")

            let message = """
            "\(row.workspace.name)" couldn't be saved. It's read-only because of a problem with its file. \
            Your edits are still in this window. Copy them before you close this window or quit.
            """
            // This save gives up before the runtime can refuse it. Saving again wouldn't help here either.
            try await makeNextSaveGiveUp(in: row, textMoves: 0)
            manager.saveWorkspaceManually()
            try await waitUntil("the alert after the first save") { manager.pendingWorkspaceSwitchBlockedNotice != nil }
            let notice = try XCTUnwrap(manager.pendingWorkspaceSwitchBlockedNotice)
            XCTAssertEqual(notice.message, message, "a save that gives up early")
            manager.dismissWorkspaceSwitchBlockedNotice(id: notice.id)

            row.editor.promptText = "typed"
            manager.saveWorkspaceManually()
            try await waitUntil("the alert after the second save") { manager.pendingWorkspaceSwitchBlockedNotice != nil }
            XCTAssertEqual(manager.pendingWorkspaceSwitchBlockedNotice?.title, "Workspace Not Saved")
            XCTAssertEqual(manager.pendingWorkspaceSwitchBlockedNotice?.message, message)
            let target = try XCTUnwrap(manager.workspaces.first { $0.id != row.workspace.id })
            let result = await manager.requestWorkspaceSwitch(to: target)
            XCTAssertEqual(result, .blocked(message))
            XCTAssertEqual(manager.pendingWorkspaceSwitchBlockedNotice?.title, "Workspace Switch Blocked")
            XCTAssertEqual(manager.activeWorkspaceID, row.workspace.id)
            XCTAssertEqual(manager.readOnlyWorkspaceWarning, warning)
            XCTAssertEqual(row.editor.promptText, "typed")
            XCTAssertEqual(try storedBytes(of: row), stored)
            XCTAssertEqual(manager.readOnlyEditsAtRisk(), [row.workspace.id: row.workspace.name])

            try goodJournal.write(to: XCTUnwrap(journalURL(of: row)))
            await row.stage.runtime.workspaceStore.reloadExternalChanges()
            try await waitUntil("the warning about the journal to clear") { manager.readOnlyWorkspaceWarning == nil }
            XCTAssertEqual(manager.readOnlyEditsAtRisk(), [:], "The runtime takes the edits again.")
            try await assertSaved(row, first: "typed", editor: "typed")
            try await assertRelaunchShows("typed", after: row)
        }

        func testStartupRecoveryDoesNotPublishAReadOnlyWarning() async throws {
            let (row, goodJournal, _) = try await reopenWithADamagedJournal(warningDelay: .seconds(60))
            XCTAssertNil(row.manager.readOnlyWorkspaceWarning)
            let pending = try XCTUnwrap(row.manager.test_pendingReadOnlyWarningTask)
            let issue = await row.manager.domainAuthorityAdmissionIssue(for: row.workspace.id)
            XCTAssertEqual(issue?.kind, .degradedReadOnly)
            XCTAssertEqual(row.manager.test_pendingReadOnlyWarningTask, pending, "A second refusal can't start the delay again.")

            try goodJournal.write(to: XCTUnwrap(journalURL(of: row)))
            await row.stage.runtime.workspaceStore.reloadExternalChanges()
            try await waitUntil("the recovery to cancel the warning") { pending.isCancelled }
            await pending.value
            XCTAssertNil(row.manager.readOnlyWorkspaceWarning)
        }

        func testAnOlderWriteThatFailsIsNotARecovery() async throws {
            try await runQuitRow("a failed write after a refusal") { row in
                row.manager.readOnlyWarningDelay = .seconds(60)
                // The runtime admits this write, then finds the file damaged, and then the write fails.
                let hold = try await holdSave(in: row, beforeItsJournalWrite: true) { row.manager.pollAndSaveState() }
                try Data("{}".utf8).write(to: row.fileURL)
                await row.stage.runtime.workspaceStore.reloadExternalChanges()
                try await waitUntil("the refusal during the write") { row.manager.test_pendingReadOnlyWarningTask != nil }
                let next = row.manager.test_pendingReadOnlyWarningTask
                try setJournalFolder(of: row, isWritable: false)
                defer { try? setJournalFolder(of: row, isWritable: true) }
                await hold.open()
                await row.manager.waitForSaves()
                XCTAssertEqual(row.manager.test_pendingReadOnlyWarningTask, next, "An older write that fails isn't a recovery.")
            }
        }

        func testAReadOnlyCatalogWarnsInExistingAndNewWindows() async throws {
            let stage = try await makeStage()
            let existing = stage.window.workspaceManager
            existing.readOnlyWarningDelay = .zero
            let workspace = try XCTUnwrap(existing.activeWorkspace)
            let (catalog, original) = try await damageCatalog(of: stage)
            try await waitUntil("the existing window to warn about the catalog") { existing.readOnlyWorkspaceWarning != nil }
            let new = await makeDomainRuntimeWindow(on: stage.runtime).workspaceManager
            try await waitUntil("the new window to warn about the catalog") { new.readOnlyWorkspaceWarning != nil }

            for (label, manager) in [("the existing window", existing), ("the new window", new)] {
                let warning = try XCTUnwrap(manager.readOnlyWorkspaceWarning, label)
                _ = await manager.domainAuthorityAdmissionIssue(for: workspace.id)
                XCTAssertEqual(manager.readOnlyWorkspaceWarning, warning, "\(label): a writable record can't clear a catalog warning")

                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspace.id })
                manager.workspaces[index].isEphemeral = true
                XCTAssertNil(manager.readOnlyWorkspaceWarning, "\(label): the workspace became temporary")
                manager.workspaces[index].isEphemeral = false

                manager.readOnlyWarningDelay = .zero
                manager.activeWorkspace = manager.createEphemeralWorkspace(name: "Temporary", repoPaths: [])
                XCTAssertNil(manager.readOnlyWorkspaceWarning, "\(label): a temporary workspace")
                manager.activeWorkspace = workspace
                XCTAssertNil(manager.readOnlyWorkspaceWarning, "\(label): returning starts a new delay")
                await manager.test_pendingReadOnlyWarningTask?.value
                XCTAssertEqual(manager.readOnlyWorkspaceWarning, warning, "\(label): after the new delay")
            }

            try original.write(to: catalog)
            await stage.runtime.workspaceStore.reloadExternalChanges()
            try await waitUntil("both catalog warnings to clear") {
                existing.readOnlyWorkspaceWarning == nil && new.readOnlyWorkspaceWarning == nil
            }
        }

        /// The warning is still delayed here, and the question can't wait for it.
        func testClosingAReadOnlyWorkspaceAsksBeforeLosingTypedText() async throws {
            let (row, _, stored) = try await reopenWithADamagedJournal(warningDelay: .seconds(60))
            let state: WindowState = row.stage.window
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            state.attachWindow(window)
            var questions: [(confirmation: WindowCloseConfirmation, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
            state.closeCoordinator.presentConfirmation = { confirmation, _, answer in
                questions.append((confirmation, answer))
                return nil
            }
            XCTAssertEqual(row.manager.readOnlyEditsAtRisk(), [:], "before an edit")

            row.editor.promptText = "typed"
            window.performClose(nil)
            row.editor.promptText = "First"
            window.performClose(nil)
            XCTAssertFalse(state.isClosing, "A second attempt doesn't answer the question, even without an edit.")
            row.editor.promptText = "typed"
            XCTAssertNil(row.manager.readOnlyWorkspaceWarning)
            XCTAssertEqual(questions.count, 1, "one question for both attempts")
            XCTAssertEqual(questions.first?.confirmation.message.contains(row.workspace.name), true, "the question names the workspace")
            questions.last?.answer(.alertSecondButtonReturn)
            XCTAssertFalse(state.isClosing, "after Cancel")
            XCTAssertEqual(row.editor.promptText, "typed", "after Cancel")

            window.performClose(nil)
            XCTAssertEqual(questions.count, 2, "a new attempt asks again")
            questions.last?.answer(.alertFirstButtonReturn)
            XCTAssertTrue(state.isClosing, "after Close Anyway")
            XCTAssertEqual(questions.count, 2, "The confirmed close asks nothing.")
            await makeWindowDisappear(state).value
            XCTAssertEqual(try storedBytes(of: row), stored)
            try await assertRelaunchShows("First", after: row)
        }

        /// Both windows show the workspace. Only the one behind has an edit.
        func testQuittingAsksAboutReadOnlyEditsInAnotherWindow() async throws {
            defer { WindowStatesManager.shared.setTerminatingForTesting(false) }
            let (unedited, _, stored) = try await reopenWithADamagedJournal(warningDelay: .seconds(60))
            let edited = await makeDomainRuntimeWindow(on: unedited.stage.runtime)
            edited.workspaceManager.readOnlyWarningDelay = .seconds(60)
            try await switchWindow(edited, to: unedited.workspace.id)

            let windows = WindowStatesManager.shared
            let coordinator = AppQuitCoordinator()
            var shutdowns: [Task<Void, Never>] = []
            let quit = {
                coordinator.admitTermination {
                    windows.signalTermination()
                    shutdowns.append(Task { await windows.saveAndStopForTermination() })
                }
            }
            var questions: [WindowCloseConfirmation] = []
            var answer = NSApplication.ModalResponse.alertSecondButtonReturn
            // The presenter and the coordinator hold each other.
            defer { coordinator.presentConfirmation = { _ in .abort } }
            coordinator.presentConfirmation = {
                questions.append($0)
                XCTAssertEqual(quit(), .terminateCancel, "a second quit during the question")
                return answer
            }
            XCTAssertEqual(windows.readOnlyEditsAtRiskOnQuit().names, [:], "before an edit")

            edited.promptManager.promptText = "typed"
            XCTAssertEqual(quit(), .terminateCancel)
            XCTAssertNil(edited.workspaceManager.readOnlyWorkspaceWarning)
            XCTAssertEqual(questions, [WindowCloseConfirmation(
                title: "Quit RepoPrompt CE?",
                message: "\(unedited.workspace.name) is read-only. Quitting may lose unsaved edits. Cancel and copy them first.",
                confirmButtonTitle: "Quit Anyway"
            )])
            XCTAssertFalse(windows.isTerminating, "after Cancel")
            XCTAssertEqual(edited.promptManager.promptText, "typed", "after Cancel")

            answer = .alertFirstButtonReturn
            XCTAssertEqual(quit(), .terminateLater)
            XCTAssertEqual(questions.count, 2, "a new quit asks again, and only once")
            XCTAssertEqual(shutdowns.count, 1)
            await shutdowns.first?.value
            XCTAssertEqual(try storedBytes(of: unedited), stored)
            try await assertRelaunchShows("First", after: unedited)
        }

        /// A damaged workspace list makes every workspace read-only, also one that no window shows.
        func testAQuitFindsTheReadOnlyEditsOfEveryOpenWindow() async throws {
            let stage = try await makeStage()
            let first: WindowState = stage.window
            let shown = try XCTUnwrap(first.workspaceManager.activeWorkspace)
            let hidden = try await addUnshownWorkspace(on: stage)
            let hiddenURL = try await runtimeWorkspace(hidden.id, in: stage.runtime).snapshot.document.fileURL
            let hiddenRow = Row(label: "a hidden workspace", stage: stage, workspace: hidden, fileURL: hiddenURL)
            let second = await makeDomainRuntimeWindow(on: stage.runtime)
            for manager in [first, second].map(\.workspaceManager) {
                manager.readOnlyWarningDelay = .seconds(60)
            }
            _ = try await damageCatalog(of: stage)
            try await waitUntil("both windows to learn of the damage") {
                [first, second].allSatisfy { $0.workspaceManager.test_pendingReadOnlyWarningTask != nil }
            }
            let windows = WindowStatesManager.shared
            XCTAssertEqual(windows.readOnlyEditsAtRiskOnQuit().names, [:], "before an edit")

            // The editor of the instructions holds typed text back for half a second.
            let shownTab = try XCTUnwrap(shown.composeTabs.first).id
            first.promptManager.typeInstructions("typed", in: .init(workspaceID: shown.id, tabID: shownTab))
            store("typed", in: hiddenRow.first, of: hiddenRow, by: second)
            let edits = windows.readOnlyEditsAtRiskOnQuit()
            XCTAssertEqual(edits.names, [shown.id: shown.name, hidden.id: hidden.name])
            XCTAssertIdentical(edits.firstWindow, first)

            second.beginClose()
            XCTAssertEqual(windows.readOnlyEditsAtRiskOnQuit().names, [shown.id: shown.name], "without the closing window")
        }

        func testASwitchStopsWhenNothingCanKeepTheEdits() async throws {
            try await runQuitRow("a journal that can't be written") { row in
                let target = try await addUnshownWorkspace(on: row.stage)
                try await waitUntil("the search to be ready") { row.manager.workspaceSearchReadinessState.isSearchAdmissible }
                // A switch cancels a load of `_git_data`, the app's own folder, that is still running.
                await row.manager.waitUntilPostSwitchGitDataLoadComplete()
                let folders = row.stage.window.workspaceFilesViewModel.rootFolders.map(\.fullPath)
                try setJournalFolder(of: row, isWritable: false)
                defer { try? setJournalFolder(of: row, isWritable: true) }
                row.editor.promptText = "typed"
                let result = await row.manager.requestWorkspaceSwitch(to: target)

                let notice = row.manager.pendingWorkspaceSwitchBlockedNotice
                XCTAssertEqual(result, try .blocked(XCTUnwrap(notice?.message)))
                XCTAssertEqual(notice?.message, """
                "\(row.workspace.name)" couldn't be saved. Its file couldn't be written. Your edits are still in this window. \
                Save the workspace again.
                """)
                XCTAssertEqual(row.manager.activeWorkspaceID, row.workspace.id)
                XCTAssertEqual(row.editor.promptText, "typed")
                XCTAssertEqual(row.stage.window.workspaceFilesViewModel.rootFolders.map(\.fullPath), folders)
                XCTAssertTrue(row.manager.workspaceSearchReadinessState.isSearchAdmissible, "the search in this workspace")

                try setJournalFolder(of: row, isWritable: true)
                try await switchWindow(row.stage.window, to: target.id)
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["typed", "Second"])
            }
        }

        /// The timer tries again by itself, so its failure stays silent. Another save can save everything while a manual
        /// save fails, because an agent start doesn't wait for other saves, or right after it.
        func testOnlyAManualSaveThatLeavesEditsBehindSaysSo() async throws {
            for (label, isManual, anotherSaveSucceeds, isRepeated) in [
                ("a manual save", true, false, false),
                ("the timer's save", false, false, false),
                ("a manual save beside one that saves everything", true, true, false),
                ("a manual save before one that saves everything", true, false, true)
            ] {
                try await runQuitRow(label) { row in
                    var titles: [String] = []
                    let subscription = row.manager.$pendingWorkspaceSwitchBlockedNotice.compactMap(\.?.title).sink { titles.append($0) }
                    defer { subscription.cancel() }
                    try await makeNextSaveGiveUp(in: row, textMoves: 0) {
                        guard anotherSaveSucceeds else { return }
                        _ = await row.manager.pollAndSaveStateWithOutcomeAsync()
                    }
                    if isManual {
                        row.manager.saveWorkspaceManually()
                    } else {
                        row.manager.test_firePollTimer()
                    }
                    if isRepeated {
                        row.manager.saveWorkspaceManually()
                    }
                    await row.manager.waitForSaves()
                    await finishQueuedMainWork()
                    let saysSo = isManual && !anotherSaveSucceeds && !isRepeated
                    XCTAssertEqual(titles, saysSo ? ["Workspace Not Saved"] : [], label)
                    XCTAssertEqual(row.manager.pendingWorkspaceSwitchBlockedNotice?.message, saysSo ? """
                    "\(row.workspace.name)" changed while it was being saved. Your edits are still in this window. \
                    Save the workspace again.
                    """ : nil, label)
                    let saved = try savedWorkspace(at: row.fileURL).composeTabs[0].promptText
                    XCTAssertEqual(saved, anotherSaveSucceeds || isRepeated ? "settled" : "First", label)

                    row.manager.saveWorkspaceManually()
                    await row.manager.waitForSaves()
                    XCTAssertNil(row.manager.pendingWorkspaceSwitchBlockedNotice, "\(label): after a save that worked")
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs[0].promptText, "settled", label)
                }
            }
        }

        // MARK: - Two writers

        func testAPinnedTabTakesAnotherWritersChanges() async throws {
            try await runQuitRow("a pinned tab", firstTab: ComposeTabState(name: "One", isPinned: true, promptText: "First")) { row in
                try await saveElsewhere(row, thenShow: "renamed") {
                    $0.composeTabs[0].isPinned = false
                    $0.composeTabs[0].name = "Theirs"
                }
                XCTAssertEqual(row.storedTab(row.first)?.name, "Theirs")
                XCTAssertEqual(row.storedTab(row.first)?.isPinned, false)

                row.manager.markWorkspaceDirty()
                try await waitForACleanVersion(row.manager)
                let saved = try XCTUnwrap(savedWorkspace(at: row.fileURL).composeTabs.first)
                XCTAssertEqual(saved.name, "Theirs", "the file after this window's save")
                XCTAssertFalse(saved.isPinned, "the file after this window's save")
            }
        }

        /// The other writer's text goes into a copy of the tab. Later texts replace it there until
        /// somebody edits the copy.
        func testTwoPromptsForOneTabAreBothKept() async throws {
            try await runQuitRow("two prompts for one tab") { row in
                let prompts = { row.manager.workspace(withID: row.workspace.id)?.composeTabs.map(\.promptText) }
                store("mine", in: row.second, of: row)
                for text in ["one", "two", "three"] {
                    try await saveElsewhere(row, thenShow: text) { $0.composeTabs[1].promptText = text }
                    XCTAssertEqual(prompts(), ["First", "mine", text])
                }
                let copy = try XCTUnwrap(row.manager.workspace(withID: row.workspace.id)?.composeTabs.last)
                XCTAssertEqual(copy.name, "Two (other window)")
                store("edited", in: copy.id, of: row)
                try await saveElsewhere(row, thenShow: "four") { $0.composeTabs[1].promptText = "four" }
                XCTAssertEqual(prompts(), ["First", "mine", "edited", "four"])

                try await waitForACleanVersion(row.manager)
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["First", "mine", "edited", "four"])
            }
        }

        func testTextStillInTheEditorIsKeptBesideAnotherWritersText() async throws {
            try await runQuitRow("text still in the editor") { row in
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                try await saveElsewhere(row) {
                    $0.composeTabs[0].promptText = "theirs"
                    $0.composeTabs[1].name = "arrived"
                }
                row.editor.promptText = "typed"
                row.manager.reloadWorkspacesFromDisk()
                try await waitUntil("the other writer's document") { row.storedTab(row.second)?.name == "arrived" }
                XCTAssertEqual(row.manager.activeWorkspace?.composeTabs.map(\.promptText), ["typed", "theirs", "Second"])
                XCTAssertEqual(row.editor.promptText, "typed")
            }
        }

        /// Going back to an earlier text is an edit too. Without the bridge, the window learns only from
        /// the outcome of its own write that the runtime has the text in between.
        func testGoingBackToAnEarlierTextStaysAnEdit() async throws {
            try await runQuitRow("back to an earlier text") { row in
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                store("between", in: row.second, of: row)
                try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace))
                store("Second", in: row.second, of: row)
                try await saveElsewhere(row) {
                    XCTAssertEqual($0.composeTabs[1].promptText, "between", "the runtime's document")
                    $0.composeTabs[1].name = "arrived"
                }
                row.manager.reloadWorkspacesFromDisk()
                try await waitUntil("the other writer's document") { row.storedTab(row.second)?.name == "arrived" }
                XCTAssertEqual(row.manager.activeWorkspace?.composeTabs.map(\.promptText), ["First", "Second"])
            }
        }

        /// The runtime has the text in between, but the save that sent it is still writing the file. A reload of the
        /// list then brings that text.
        func testGoingBackDuringASaveStaysAnEdit() async throws {
            try await runQuitRow("a reload during a save") { row in
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                let hold = try await holdSave(in: row) {
                    store("between", in: row.second, of: row)
                    row.manager.pollAndSaveState()
                }
                store("Second", in: row.second, of: row)
                let another = makeWorkspace("Another", on: row.stage)
                _ = try await createSavedWorkspace(another, in: row.stage.runtime, storage: row.stage.storage)
                row.manager.reloadWorkspacesFromDisk()
                try await waitUntil("the reload") { row.manager.workspace(withID: another.id) != nil }
                XCTAssertEqual(row.storedTab(row.second)?.promptText, "Second")
                await hold.open()
                await row.manager.waitForSaves()
            }
        }

        /// The runtime has taken the text in between when the other writer renames the tab, so it refuses the file write.
        func testGoingBackDuringASaveStaysAnEditBesideAnotherWritersRename() async throws {
            for hearsOfTheRename in [true, false] {
                try await runQuitRow(hearsOfTheRename ? "after the event" : "without an event") { row in
                    if !hearsOfTheRename {
                        row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                    }
                    let hold = try await holdSave(in: row) {
                        store("between", in: row.second, of: row)
                        row.manager.pollAndSaveState()
                    }
                    store("Second", in: row.second, of: row)
                    try await saveElsewhere(row, thenShow: hearsOfTheRename ? "arrived" : nil, writesFile: false) {
                        XCTAssertEqual($0.composeTabs[1].promptText, "between", "\(row.label): the runtime's document")
                        $0.composeTabs[1].name = "Theirs"
                    }
                    await hold.open()
                    await row.manager.waitForSaves()
                    try await waitForACleanVersion(row.manager)
                    let saved = try savedWorkspace(at: row.fileURL).composeTabs[1]
                    XCTAssertEqual([saved.name, saved.promptText], ["Theirs", "Second"], row.label)
                }
            }
        }

        /// The save starts over with the merged workspace. Its own copy is from before the other change.
        func testARunningSaveDoesNotUndoAnotherWritersChange() async throws {
            try await runQuitRow("a change during a save") { shown in
                let workspace = try await addUnshownWorkspace(on: shown.stage)
                let snapshot = await shown.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                let unshown = try Row(
                    label: "a workspace that isn't shown",
                    stage: shown.stage,
                    workspace: workspace,
                    fileURL: XCTUnwrap(snapshot).document.fileURL
                )
                for row in [shown, unshown] {
                    store("mine", in: row.second, of: row)
                    row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                        guard workspaceID == row.workspace.id else { return }
                        await row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                        try? await self.saveElsewhere(row, thenShow: "arrived") { $0.composeTabs[0].name = "Theirs" }
                    }
                    try await waitForACleanVersion(row.manager, workspaceID: row.workspace.id)
                    let saved = try savedWorkspace(at: row.fileURL).composeTabs
                    XCTAssertEqual(saved.map(\.name), ["Theirs", "Two"], row.label)
                    XCTAssertEqual(saved.map(\.promptText), ["First", "mine"], row.label)
                }
            }
        }

        /// The window knows the runtime's newest revision before it has that document, as after the first check of an
        /// agent start.
        func testAWriteBetweenTwoEventsKeepsTheOtherWindowsTab() async throws {
            let writes: [(label: String, write: (Row) async throws -> Void)] = [
                ("a working commit", { row in
                    try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace))
                    // The first commit was refused, and the next one is queued.
                    await self.finishSaves(in: row)
                }),
                ("a save", { _ = await $0.manager.pollAndSaveStateWithOutcomeAsync() })
            ]
            for (label, write) in writes {
                try await runQuitRow(label) { row in
                    row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                    try await saveElsewhere(row) { $0.composeTabs.append(ComposeTabState(name: "Three", promptText: "theirs")) }
                    _ = await row.manager.domainAuthorityAdmissionIssue(for: row.workspace.id)
                    store("mine", in: row.second, of: row)
                    try await write(row)
                    let prompts = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model.composeTabs.map(\.promptText)
                    XCTAssertEqual(prompts, ["First", "mine", "theirs"], "\(label): the runtime")
                    try await waitForACleanVersion(row.manager)
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), prompts, "\(label): the file")
                }
            }
        }

        /// The window doesn't hear of the other writer, so the runtime refuses the save. The other change is only in
        /// the journal, so this window must save it, although it has no edit of its own.
        func testARefusedSaveStartsOverOnce() async throws {
            for refusals in [1, 2] {
                try await runQuitRow("refusals: \(refusals)") { row in
                    try await waitUntil("the window to link a chat") { row.storedTab(row.first)?.activeChatSessionID != nil }
                    try await typeAndSettle("typed", in: row)
                    try await waitForACleanVersion(row.manager)
                    row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                    saveElsewhereDuringSaves(of: row, writesFile: false) {
                        $0.composeTabs[1].promptText = "there, \($1)"
                        return $1 <= refusals
                    }
                    row.manager.saveWorkspaceManually()
                    await row.manager.waitForSaves()
                    await finishQueuedMainWork()
                    XCTAssertEqual(row.manager.pendingWorkspaceSwitchBlockedNotice?.message, refusals == 1 ? nil : """
                    "\(row.workspace.name)" changed while it was being saved. Your edits are still in this window. \
                    Save the workspace again.
                    """, row.label)
                    XCTAssertEqual(row.storedTab(row.second)?.promptText, "there, \(refusals)", "\(row.label): the window")
                    _ = await row.manager.pollAndSaveStateWithOutcomeAsync()
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["typed", "there, \(refusals)"], row.label)
                }
            }
        }

        /// A window that knows only the first of the three revisions still has the runtime's text.
        func testARevisionThatRisesWithTheSameTextDoesNotBlockSaves() async throws {
            try await runQuitRow("the same text at a later revision") { row in
                try await typeAndSettle("typed", in: row)
                try await waitForACleanVersion(row.manager)
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                let original = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).snapshot
                try await saveElsewhere(row) { $0.composeTabs[1].promptText = "theirs" }
                // Encoding the workspace again can give other bytes.
                let outcome = await row.stage.runtime.workspaceStore.execute(.init(
                    operationID: UUID(),
                    expectedWorkspaceRevision: original.revisions.workingRevision + 1,
                    origin: .appPresentation(windowID: -1),
                    command: .replaceWorkingDocument(original.document)
                ))
                XCTAssertEqual(outcome.after?.workingRevision, original.revisions.workingRevision + 2)
                store("mine", in: row.second, of: row)
                row.manager.saveWorkspaceManually()
                await row.manager.waitForSaves()
                await finishQueuedMainWork()
                XCTAssertNil(row.manager.pendingWorkspaceSwitchBlockedNotice)
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["typed", "mine"])
            }
        }

        /// The change comes while an earlier save writes the file, and its own save is still to come.
        func testARenameDuringASaveStays() async throws {
            let changes: [(label: String, change: (Row) -> Void, isDone: (WorkspaceModel?) -> Bool)] = [
                ("the name", { $0.manager.renameWorkspace($0.workspace, newName: "Renamed") }, { $0?.name == "Renamed" }),
                ("the hidden state", { $0.manager.setWorkspaceHidden($0.workspace, hidden: true) }, { $0?.isHiddenInMenus == true })
            ]
            for (label, change, isDone) in changes {
                try await runQuitRow(label) { row in
                    let earlierSave = try await holdSave(in: row) { row.manager.pollAndSaveState() }
                    let ownSave = WindowRestoreHold()
                    addTeardownBlock { await ownSave.open() }
                    row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                        guard workspaceID == row.workspace.id else { return }
                        await ownSave.enterAndWait(workspaceID: workspaceID)
                    }
                    change(row)
                    try await waitUntil("its own save to reach its hold") { await ownSave.workspaceID != nil }
                    await earlierSave.open()
                    await row.manager.waitForSaves()
                    XCTAssertTrue(isDone(row.manager.workspace(withID: row.workspace.id)), "\(label): the window after the earlier save")
                    await ownSave.open()
                    try await waitUntil("the file to have \(label)") { isDone(try? savedWorkspace(at: row.fileURL)) }
                }
            }
        }

        /// A rename and an agent start save at once, without waiting for a save that is still writing the file.
        /// That one is refused afterwards, and only its second try can save what was typed since.
        func testADirectSaveDuringAScheduledOneShowsNoAlert() async throws {
            try await runQuitRow("a direct save during a scheduled one") { row in
                var titles: [String] = []
                let subscription = row.manager.$pendingWorkspaceSwitchBlockedNotice.compactMap(\.?.title).sink { titles.append($0) }
                defer { subscription.cancel() }
                let hold = try await holdSave(in: row) { row.manager.saveWorkspaceManually() }
                store("direct", in: row.second, of: row)
                let workspace = try XCTUnwrap(row.manager.workspace(withID: row.workspace.id))
                _ = try await row.manager.saveWorkspaceToFileAsync(workspace)
                store("later", in: row.second, of: row)
                await hold.open()
                await row.manager.waitForSaves()
                await finishQueuedMainWork()
                XCTAssertEqual(titles, [])
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["held", "later"])
            }
        }

        /// A window can't delete a workspace that is shown anywhere, so this one isn't.
        func testASaveDoesNotBringBackADeletedWorkspace() async throws {
            for hearsOfTheDeletion in [true, false] {
                try await runQuitRow(hearsOfTheDeletion ? "after the event" : "before the event") { row in
                    let deleted = try await addUnshownWorkspace(on: row.stage)
                    if !hearsOfTheDeletion {
                        row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                    }
                    let hold = WindowRestoreHold()
                    addTeardownBlock { await hold.open() }
                    let store = row.stage.runtime.workspaceStore
                    await store.testSetBeforeWorkingPersistence { workspaceID in
                        guard workspaceID == deleted.id else { return }
                        await hold.enterAndWait(workspaceID: workspaceID)
                    }
                    var edited = try XCTUnwrap(row.manager.workspace(withID: deleted.id))
                    edited.composeTabs[0].promptText = "typed"
                    try row.manager.workspaces[XCTUnwrap(row.manager.workspaces.firstIndex { $0.id == deleted.id })] = edited
                    let commit = Task { await row.manager.debugPublishWorkingDocumentToDomainAuthority(edited) }
                    try await waitUntil("the commit to reach its hold") { await hold.workspaceID != nil }
                    let save = Task { try await row.manager.saveWorkspaceToFileAsync(edited) }
                    await finishQueuedMainWork()

                    let deletion = await otherWriter(on: row.stage.runtime).delete(
                        workspaceID: deleted.id,
                        expectedCatalogRevision: nil,
                        expectedWorkspaceRevision: nil
                    )
                    XCTAssertEqual(deletion.disposition, .applied)
                    if hearsOfTheDeletion {
                        try await waitUntil("the window to drop it") { row.manager.workspace(withID: deleted.id) == nil }
                    }
                    await hold.open()
                    await commit.value
                    _ = await save.result
                    let found = await store.canonicalWorkspaceSnapshot(deleted.id)
                    XCTAssertNil(found, row.label)
                }
            }
        }

        /// The pinned tab keeps the deleted workspace in the window, so its saves still run.
        func testSavingAfterDeletionKeepsPinnedEditsInTheWindowOnly() async throws {
            let pinned = ComposeTabState(name: "One", isPinned: true, promptText: "First")
            try await runQuitRow("a deleted workspace with a pinned tab", firstTab: pinned) { row in
                let id = row.workspace.id
                try await waitUntil("the window to link a chat") { row.storedTab(row.first)?.activeChatSessionID != nil }
                try await waitForACleanVersion(row.manager)
                await finishSaves(in: row)
                XCTAssertNotNil(row.manager.baseDigest(of: id))
                let deletion = await otherWriter(on: row.stage.runtime).delete(
                    workspaceID: id,
                    expectedCatalogRevision: nil,
                    expectedWorkspaceRevision: nil
                )
                XCTAssertEqual(deletion.disposition, .applied)
                try await waitUntil("the window to hear of the deletion") { row.manager.baseDigest(of: id) == nil }
                // A later list lacks the workspace too, and by then the window has no base to compare with.
                try await show(row.stage.runtime.workspaceStore.snapshot(), in: row)
                XCTAssertEqual(row.manager.activeWorkspaceID, id)
                XCTAssertEqual(row.storedTab(row.first)?.isPinned, true)

                let savedVersion = try XCTUnwrap(row.manager.debugLastSavedVersionForWorkspace(id))
                var notices: [WorkspaceSwitchBlockedNotice] = []
                let subscription = row.manager.$pendingWorkspaceSwitchBlockedNotice.compactMap(\.self).sink { notices.append($0) }
                defer { subscription.cancel() }
                await row.manager.saveAndExitToFallback()
                XCTAssertEqual(row.manager.activeWorkspaceID, id, "Save & Exit without an edit")
                XCTAssertEqual(notices.count, 1, "Save & Exit without an edit")

                store("only here", in: row.second, of: row)
                let saves: [(label: String, save: () async -> Void, alerts: Int)] = [
                    ("the timer's save", { row.manager.test_firePollTimer() }, 1),
                    ("a manual save", { row.manager.saveWorkspaceManually() }, 2),
                    ("Save & Exit", {
                        row.editor.promptText = "still typed"
                        await row.manager.saveAndExitToFallback()
                        XCTAssertEqual(row.storedTab(row.first)?.promptText, "still typed")
                    }, 3)
                ]
                for (label, save, alerts) in saves {
                    await save()
                    await row.manager.waitForSaves()
                    await finishQueuedMainWork()
                    XCTAssertEqual(notices.count, alerts, label)
                    XCTAssertEqual(row.manager.activeWorkspaceID, id, label)
                    let found = await row.stage.runtime.workspaceStore.canonicalWorkspaceSnapshot(id)
                    XCTAssertNil(found, "\(label): the runtime")
                    XCTAssertEqual(row.storedTab(row.second)?.promptText, "only here", label)
                    XCTAssertEqual(row.manager.debugLastSavedVersionForWorkspace(id), savedVersion, label)
                    XCTAssertGreaterThan(row.manager.debugStateVersionForWorkspace(id), savedVersion, label)
                }
                for notice in notices {
                    XCTAssertEqual(notice.title, "Workspace Not Saved")
                    XCTAssertEqual(notice.unsavedWorkspaceID, id)
                    XCTAssertEqual(notice.message, """
                    "\(row.workspace.name)" was deleted. Your edits are still in this window. \
                    Copy them before switching workspaces or closing this window.
                    """)
                }

                // A failure that doesn't say why gets the same advice, because the window has no base.
                row.manager.setWorkspacePersistenceOutcomeOverrideForTesting(.rejected(reason: "workspace_unavailable"))
                row.manager.saveWorkspaceManually()
                await row.manager.waitForSaves()
                await finishQueuedMainWork()
                XCTAssertEqual(notices.count, 4)
                XCTAssertEqual(notices.last?.message, """
                "\(row.workspace.name)" couldn't be saved. Your edits are still in this window. \
                Copy them before switching workspaces or closing this window.
                """)
                row.manager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)

                // A damaged workspace list makes every workspace read-only, but this one is still gone after a repair.
                row.manager.readOnlyWarningDelay = .zero
                let (list, original) = try await damageCatalog(of: row.stage)
                try await waitUntil("the window to hear of the damage") { row.manager.readOnlyWorkspaceWarning != nil }
                let alerts: [(outcome: WorkspacePersistenceOutcome?, problem: String, advice: String)] = [
                    (nil, "was deleted.", "Copy them before switching workspaces or closing this window."),
                    (
                        .rejected(reason: "workspace_unavailable"),
                        "couldn't be saved. It's read-only because of a problem with its file.",
                        "Copy them before you switch workspaces, close this window, or quit."
                    )
                ]
                for (outcome, problem, advice) in alerts {
                    row.manager.setWorkspacePersistenceOutcomeOverrideForTesting(outcome)
                    row.manager.saveWorkspaceManually()
                    await row.manager.waitForSaves()
                    await finishQueuedMainWork()
                    XCTAssertEqual(notices.last?.message, """
                    "\(row.workspace.name)" \(problem) Your edits are still in this window. \(advice)
                    """, "a read-only list")
                }
                row.manager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                try original.write(to: list)

                _ = await row.stage.runtime.shutdown()
                let catalog = try await startDomainRuntime(on: row.stage.storage).workspaceStore.snapshot()
                XCTAssertTrue(catalog.isBootstrapped)
                XCTAssertFalse(catalog.workspaces.contains { $0.document.workspaceID == id }, "after a restart")
            }
        }

        /// A save takes over the revision of the list on disk, but not the deletions in that list. So this window's base has
        /// the deletion's revision before the window hears of the deletion.
        func testSaveAndExitStaysAfterADeletionThatAnotherSaveOvertook() async throws {
            let pinned = ComposeTabState(name: "One", isPinned: true, promptText: "First")
            try await runQuitRow("a deletion behind another save", firstTab: pinned) { row in
                let id = row.workspace.id
                let runtime = row.stage.runtime
                let other = try await addUnshownWorkspace(on: row.stage)
                let otherURL = try await runtimeWorkspace(other.id, in: runtime).snapshot.document.fileURL
                let otherRow = Row(label: "the other workspace", stage: row.stage, workspace: other, fileURL: otherURL)
                try await waitUntil("the window to link a chat") { row.storedTab(row.first)?.activeChatSessionID != nil }
                try await typeAndSettle("typed", in: row)
                try await waitForACleanVersion(row.manager)
                await finishSaves(in: row)

                // The test's runtimes never reload the list by themselves, so this one can't read the deletion yet.
                let deletion = try await otherWriter(on: startDomainRuntime(on: row.stage.storage)).delete(
                    workspaceID: id,
                    expectedCatalogRevision: nil,
                    expectedWorkspaceRevision: nil
                )
                XCTAssertEqual(deletion.disposition, .applied)
                try await saveElsewhere(otherRow, thenShow: "saved after the deletion") { _ in }
                let list = await runtime.workspaceStore.snapshot()
                XCTAssertEqual(list.catalogRevision, deletion.catalogRevision, "the other save took over the revision")
                XCTAssertTrue(list.workspaces.contains { $0.document.workspaceID == id }, "but not the deletion")

                store("only here", in: row.second, of: row)
                _ = await row.manager.pollAndSaveStateWithOutcomeAsync()
                try await waitUntil("the window to hear of the deletion") { row.manager.baseDigest(of: id) == nil }
                let message = """
                "\(row.workspace.name)" was deleted. Your edits are still in this window. \
                Copy them before switching workspaces or closing this window.
                """
                let result = await row.manager.saveAndExitToFallback()
                XCTAssertEqual(result, .blocked(message))
                XCTAssertEqual(row.manager.pendingWorkspaceSwitchBlockedNotice?.message, message)
                XCTAssertEqual(row.manager.activeWorkspaceID, id)
                XCTAssertEqual(row.storedTab(row.second)?.promptText, "only here")
            }
        }

        /// The start's own save must not be the first to meet the other window's document.
        func testAnAgentStartTakesInWhatAnotherWindowSaved() async throws {
            try await runQuitRow("an agent start") { row in
                try await typeAndSettle("typed", in: row)
                try await waitForACleanVersion(row.manager)
                row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
                try await saveElsewhere(row) {
                    $0.composeTabs[0].name = "Theirs"
                    $0.composeTabs.append(ComposeTabState(name: "Three", promptText: "theirs"))
                }
                store("mine", in: row.second, of: row)
                try await row.manager.withAgentSessionAdmission(
                    workspaceID: row.workspace.id,
                    admissionID: UUID(),
                    refreshCanonicalState: true
                ) {
                    XCTAssertEqual(row.manager.activeWorkspace?.composeTabs.map(\.name), ["Theirs", "Two", "Three"], "before its save")
                    _ = await row.manager.pollAndSaveStateWithOutcomeAsync()
                }
                let saved = try savedWorkspace(at: row.fileURL).composeTabs
                XCTAssertEqual(saved.map(\.name), ["Theirs", "Two", "Three"], "the file")
                XCTAssertEqual(saved.map(\.promptText), ["typed", "mine", "theirs"], "the file")
            }
        }

        /// This window has no edit of its own, so another window's text doesn't move its version. A save starts over
        /// only once. The second text is only in the journal, so this window must save again.
        func testASaveDoesNotUndoATextThatArrivesBeforeItIsSent() async throws {
            for arrivals in [1, 2] {
                try await runQuitRow("arrivals: \(arrivals)") { row in
                    // Opening the workspace moves the version too, which would start the save over by itself.
                    try await waitUntil("the window to link a chat") { row.storedTab(row.first)?.activeChatSessionID != nil }
                    try await typeAndSettle("typed", in: row)
                    try await waitForACleanVersion(row.manager)
                    row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, remainingRetryCount in
                        guard workspaceID == row.workspace.id, remainingRetryCount == 1 || arrivals == 2 else { return }
                        do {
                            try await self.saveElsewhere(row, thenShow: "retries left: \(remainingRetryCount)", writesFile: remainingRetryCount == 1) {
                                $0.composeTabs[1].promptText = "there, \(remainingRetryCount)"
                            }
                        } catch {
                            XCTFail("\(row.label): \(error)")
                        }
                    }
                    row.manager.saveWorkspaceManually()
                    await row.manager.waitForSaves()
                    await finishQueuedMainWork()
                    XCTAssertEqual(row.manager.pendingWorkspaceSwitchBlockedNotice?.message, arrivals == 1 ? nil : """
                    "\(row.workspace.name)" changed while it was being saved. Your edits are still in this window. \
                    Save the workspace again.
                    """, row.label)
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), ["typed", "there, 1"], row.label)
                    let texts = ["typed", arrivals == 2 ? "there, 0" : "there, 1"]
                    let runtimes = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime).model
                    XCTAssertEqual(runtimes.composeTabs.map(\.promptText), texts, "\(row.label): the runtime")
                    row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                    _ = await row.manager.pollAndSaveStateWithOutcomeAsync()
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), texts, "\(row.label): the next save")
                }
            }
        }

        /// This window shows the other window's instructions and must not bring its own old ones back, neither with a save
        /// nor with another setting that it changes.
        func testASaveInAnotherWindowKeepsNewInstructions() async throws {
            try await runQuitRow("new instructions there") { row in
                let settings = row.stage.window.contextBuilderAgentViewModel
                let promptID = UUID()
                settings.contextBuilderInstructions = "mine"
                try await waitForACleanVersion(row.manager)
                settings.selectedFollowUpType = .review
                try await saveElsewhere(row, thenShow: "arrived") { $0.composeTabs[0].contextBuilder.instructions = "theirs" }
                XCTAssertEqual(settings.contextBuilderInstructions, "theirs", "this window")
                settings.selectedContextBuilderPromptIDs = [promptID]
                try await waitForACleanVersion(row.manager)
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs[0].contextBuilder, ContextBuilderTabConfig(
                    instructions: "theirs", followUpTypeRaw: "review", selectedContextBuilderPromptIDs: [promptID]
                ), "the file")
            }
        }

        /// Typed text is stored half a second after the last key press. Another window's document arrives before that.
        func testTypedInstructionsWinOverAnotherWindow() async throws {
            let rows: [(label: String, change: (inout WorkspaceModel) -> Void)] = [
                ("other instructions there", { $0.composeTabs[0].contextBuilder.instructions = "theirs" }),
                ("the tab closed there", {
                    $0.composeTabs.removeFirst()
                    $0.activeComposeTabID = $0.composeTabs[0].id
                })
            ]
            for (label, change) in rows {
                try await runQuitRow(label) { row in
                    row.editor.typeInstructions("typed", in: row.identity(row.first))
                    try await saveElsewhere(row, thenShow: "arrived", change)
                    XCTAssertEqual(row.storedTab(row.first)?.contextBuilder.instructions, "typed", label)
                }
            }
        }

        /// Typed instructions are stored half a second after the last key press. The tab that comes to the front before
        /// that must not get them, even if they are asked for while the editor still shows the earlier tab.
        func testTypedInstructionsStayInTheirTab() async throws {
            for closes in [false, true] {
                try await runQuitRow(closes ? "a close" : "a switch") { row in
                    let editor = try showContextBuilder(of: row.stage.window)
                    await type("typed", into: editor)
                    var shownAtTheRequest: String?
                    let request = NotificationCenter.default.publisher(for: .activeComposeTabChanged)
                        .filter { $0.userInfo?["windowID"] as? Int == row.editor.windowID && $0.userInfo?["tabID"] as? UUID == row.second }
                        .first()
                        .sink { _ in
                            shownAtTheRequest = editor.string
                            row.editor.storeTypedInstructions()
                        }
                    defer { request.cancel() }
                    if closes {
                        _ = await row.editor.closeComposeTab(row.first)
                    } else {
                        await row.editor.switchComposeTab(row.second)
                    }
                    XCTAssertEqual(shownAtTheRequest, "typed", "\(row.label): the editor at the request")
                    XCTAssertEqual(row.storedTab(row.first)?.contextBuilder.instructions, closes ? nil : "typed", row.label)
                    XCTAssertEqual(row.storedTab(row.second)?.contextBuilder.instructions, "", row.label)

                    try await waitUntil("the editor to show the tab in front") { editor.string.isEmpty }
                    await type("next", into: editor)
                    try await waitUntil("the tab in front to get its own text") {
                        row.storedTab(row.second)?.contextBuilder.instructions == "next"
                    }
                }
            }
        }

        /// All tabs share one text view. Its undo history must not carry a text into another tab.
        func testUndoStaysInItsTab() async throws {
            try await runQuitRow("two tabs with the same text") { row in
                let editor = try showContextBuilder(of: row.stage.window)
                await type("pasted", into: editor)
                editor.undoManager?.undo()
                XCTAssertEqual(editor.string, "")
                XCTAssertEqual(editor.undoManager?.canRedo, true)
                await row.editor.switchComposeTab(row.second)
                try await waitUntil("the editor to forget the other tab's edits") { editor.undoManager?.canRedo == false }
            }
        }

        /// Consolidating duplicates leaves a hidden duplicate whose tabs have the same IDs. Its place in the list depends
        /// on its name.
        func testSettingsGoToTheShownWorkspaceIfAnotherHasTheSameTab() async throws {
            try await runQuitRow("With the same tab in another workspace") { row in
                let duplicate = try await addUnshownWorkspace(on: row.stage, firstTab: row.workspace.composeTabs[0])
                XCTAssertEqual(row.manager.workspaces.first { $0.composeTabs.contains { $0.id == row.first } }?.id, duplicate.id)
                let editor = try showContextBuilder(of: row.stage.window)
                await type("typed", into: editor)
                row.editor.storeTypedInstructions()
                let (settings, promptID) = (row.stage.window.contextBuilderAgentViewModel, UUID())
                settings.selectedFollowUpType = .review
                settings.selectedContextBuilderPromptIDs = [promptID]
                XCTAssertEqual(row.storedTab(row.first)?.contextBuilder, ContextBuilderTabConfig(
                    instructions: "typed", followUpTypeRaw: "review", selectedContextBuilderPromptIDs: [promptID]
                ))
                let hidden = row.manager.workspace(withID: duplicate.id)?.composeTabs[0].contextBuilder
                XCTAssertEqual(hidden, ContextBuilderTabConfig(), "the hidden duplicate")
            }
        }

        /// Nobody types in the second window. Its save must not bring back what it showed before.
        func testASaveInASecondWindowKeepsWhatTheFirstOneTyped() async throws {
            try await runQuitRow("two windows") { row in
                let other = await makeDomainRuntimeWindow(on: row.stage.runtime)
                try await switchWindow(other, to: row.workspace.id)
                let (here, there) = try (showContextBuilder(of: row.stage.window), showContextBuilder(of: other))
                for text in ["old", "new"] {
                    here.selectAll(nil)
                    await type(text, into: here)
                    row.manager.saveWorkspaceManually()
                    try await waitUntil("the second window to show \(text)") { there.string == text }
                }
                other.workspaceManager.saveWorkspaceManually()
                await other.workspaceManager.waitForSaves()
                await finishQueuedMainWork()
                XCTAssertEqual([here.string, there.string], ["new", "new"])
                XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs[0].contextBuilder.instructions, "new")
            }
        }

        /// Another window's document arrives without the folder, before this window has saved it.
        func testAFolderAddedHereSurvivesAnotherWritersSave() async throws {
            try await runQuitRow("a folder added here") { row in
                let added = try makeTestDirectory(name: "AddedFolder").path
                let index = try XCTUnwrap(row.manager.workspaces.firstIndex { $0.id == row.workspace.id })
                row.manager.workspaces[index].repoPaths.append(added)
                try await saveElsewhere(row, thenShow: "arrived") { $0.composeTabs[1].name = "Theirs" }
                try await waitForACleanVersion(row.manager)
                let saved = try savedWorkspace(at: row.fileURL)
                XCTAssertEqual(saved.repoPaths, row.workspace.repoPaths + [added])
                XCTAssertEqual(saved.composeTabs.map(\.name), ["One", "Theirs"])
            }
        }

        /// An edit is in the runtime's journal but not in the file when the file disappears.
        func testAWorkspaceWithoutItsFileIsSavedAgain() async throws {
            for relaunches in [false, true] {
                try await runQuitRow(relaunches ? "after a relaunch" : "in the same window") { row in
                    store("in the journal", in: row.second, of: row)
                    try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace))
                    try FileManager.default.removeItem(at: row.fileURL.deletingLastPathComponent())
                    let window: WindowState = relaunches ? try await assertRelaunchShows("First", after: row) : row.stage.window
                    // Listing the workspaces also looks for merges that nobody has finished undoing.
                    _ = await window.workspaceManager.loadWorkspaceSnapshotFromDisk()

                    window.promptManager.promptText = "typed later"
                    try await waitForACleanVersion(window.workspaceManager)
                    let prompts = try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText)
                    XCTAssertEqual(prompts, ["typed later", "in the journal"], row.label)
                }
            }
        }

        /// A list reload can have read the runtime just before this window's own commit.
        func testAnOlderSnapshotDoesNotBringOldTextBack() async throws {
            try await runQuitRow("an older snapshot") { row in
                let older = await row.stage.runtime.workspaceStore.snapshot()
                store("newest", in: row.second, of: row)
                try await row.manager.debugPublishWorkingDocumentToDomainAuthority(XCTUnwrap(row.manager.activeWorkspace))
                try show(older, in: row)
                XCTAssertEqual(row.storedTab(row.second)?.promptText, "newest")
            }
        }

        /// All three writes are done before the window hears of the first. The new workspace starts at a
        /// revision below the one this window knows.
        func testAWindowTakesAWorkspaceThatWasDeletedAndCreatedAtOnce() async throws {
            try await runQuitRow("deleted and created at once") { row in
                try await saveElsewhere(row, thenShow: "a later revision") { _ in }
                let workspaceStore = row.stage.runtime.workspaceStore
                let newest = await workspaceStore.canonicalWorkspaceSnapshot(row.workspace.id)
                let revision = try XCTUnwrap(newest).revisions.workingRevision
                let document = { (text: String) throws -> DomainWorkspaceDocument in
                    var workspace = row.workspace
                    workspace.composeTabs[0].promptText = text
                    return try DomainWorkspaceDocument.decode(
                        documentBytes: JSONEncoder().encode(workspace),
                        fileURL: row.fileURL
                    )
                }
                // The window handles the first event only after all three writes, so that event's snapshot
                // shows the new workspace already.
                let commands: [(DomainWorkspaceCommand, UInt64)] = try [
                    (.replaceWorkingDocument(document("before the deletion")), revision),
                    (.deleteWorkspace(workspaceID: row.workspace.id), revision + 1),
                    (.createWorkspace(document("created again")), 0)
                ]
                let finished = DispatchSemaphore(value: 0)
                Task.detached {
                    for (command, revision) in commands {
                        _ = await workspaceStore.execute(.init(
                            operationID: UUID(),
                            expectedWorkspaceRevision: revision,
                            origin: .appPresentation(windowID: -1),
                            command: command
                        ))
                    }
                    finished.signal()
                }
                XCTAssertEqual(finished.wait(timeout: .now() + 5), .success, "the three writes")
                try await waitUntil("the window to take the new workspace") {
                    row.storedTab(row.first)?.promptText == "created again"
                }
            }
        }

        /// The cleanup puts the duplicate's tab into the window's list before it saves.
        func testAFailedCleanupKeepsItsTabOnlyIfTheRuntimeHasIt() async throws {
            for (label, runtimeHasTheTab, texts) in [
                ("an edit stops the cleanup", false, ["First", "typed"]),
                ("the runtime can't write the file", true, ["First", "mine", "duplicate"])
            ] {
                try await runQuitRow(label) { row in
                    // Soon after a workspace opens, the window links a new chat to the selected tab and
                    // records the open folders there. If that happens during the cleanup, it can skip the
                    // duplicate before its save, and both rows need that save.
                    try await waitUntil("the window to finish opening the workspace") {
                        guard let tab = row.storedTab(row.first) else { return false }
                        return tab.activeChatSessionID != nil && !tab.expandedFolders.isEmpty
                    }
                    // The runtime's current document is one that this window sent.
                    store("mine", in: row.second, of: row)
                    try await waitForACleanVersion(row.manager)
                    let duplicate = WorkspaceModel(
                        name: "Duplicate",
                        repoPaths: row.workspace.repoPaths,
                        composeTabs: [ComposeTabState(name: "Only in the duplicate", isPinned: true, promptText: "duplicate")]
                    )
                    _ = try await createSavedWorkspace(duplicate, in: row.stage.runtime, storage: row.stage.storage)
                    try await waitUntil("the window to list the duplicate") {
                        row.manager.workspace(withID: duplicate.id) != nil
                    }
                    row.manager.setDuplicateCleanupBackupDirectoryForTesting(row.stage.storage.appendingPathComponent("backups"))
                    let folder = row.fileURL.deletingLastPathComponent().path
                    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
                    row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { workspaceID, _, _ in
                        guard workspaceID == row.workspace.id else { return }
                        await row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                        let texts = await row.manager.workspace(withID: workspaceID)?.composeTabs.map(\.promptText)
                        XCTAssertEqual(texts, ["First", "mine", "duplicate"], "\(label): the window's copy during the save")
                        if runtimeHasTheTab {
                            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
                        } else {
                            await self.store("typed", in: row.second, of: row)
                        }
                    }
                    let cleanup = await row.manager.consolidateDuplicateWorkspaces()
                    XCTAssertEqual(cleanup.skipped.map(\.workspaceID), [duplicate.id], label)
                    let afterCleanup = row.manager.activeWorkspace?.composeTabs.map(\.promptText)
                    XCTAssertEqual(afterCleanup, texts, "\(label): \(cleanup.skipped.map(\.reason))")

                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
                    row.manager.markWorkspaceDirty()
                    try await waitForACleanVersion(row.manager)
                    XCTAssertEqual(try savedWorkspace(at: row.fileURL).composeTabs.map(\.promptText), texts, label)
                }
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
            XCTAssertEqual(tabStripUpdates, 0, "\(row.label): the save reloaded the tab strip")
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
            XCTAssertEqual(row.editor.promptText, "newer", "\(row.label): the editor before the save")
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
            // The first tab still has "held", which the canceled save never delivered. The other writer's
            // text goes into its copy. The second tab gets a text and then its old one back.
            for (tabID, text) in [(row.first, "newer"), (row.second, "newer"), (row.second, "Second")] {
                var changed = try XCTUnwrap(row.manager.workspace(withID: row.workspace.id))
                let index = try XCTUnwrap(changed.composeTabs.firstIndex { $0.id == tabID })
                changed.composeTabs[index].promptText = text
                _ = try await otherWriter(on: row.stage.runtime).save(
                    changed,
                    fileURL: row.fileURL,
                    expectedWorkspaceRevision: runtimeWorkspace(row.workspace.id, in: row.stage.runtime).snapshot.revisions.workingRevision,
                    expectedContentDigest: nil
                )
                let shownIn = tabID == row.first ? WorkspaceDocumentMerge.copyID(of: tabID, number: 1) : tabID
                try await waitUntil("this window to get \(text)") { row.storedTab(shownIn)?.promptText == text }
            }
            if duringASave {
                await cancelTheSave()
            }
            row.manager.markWorkspaceDirty()
            try await assertSaved(row, first: "held", editor: "held")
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

        private func makeRow(_ label: String, on stage: Stage, firstTab: ComposeTabState? = nil) async throws -> Row {
            let workspace = makeWorkspace(label, on: stage, firstTab: firstTab)
            let fileURL = try await createSavedWorkspace(workspace, in: stage.runtime, storage: stage.storage)
            try await switchWindow(stage.window, to: workspace.id)
            XCTAssertEqual(stage.window.promptManager.promptText, "First", "\(label): the editor at the start")
            return Row(label: label, stage: stage, workspace: workspace, fileURL: fileURL)
        }

        /// Hands the window a list from the runtime, as an event or a list reload does.
        private func show(_ snapshot: DomainWorkspaceCatalogSnapshot, in row: Row) throws {
            func byID<Value>(_ value: (DomainWorkspaceSnapshot) -> Value) -> [UUID: Value] {
                Dictionary(uniqueKeysWithValues: snapshot.workspaces.map { ($0.document.workspaceID, value($0)) })
            }
            try row.manager.applyDomainWorkspaceProjection(
                snapshot.workspaces.map {
                    try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                        documentBytes: $0.document.documentBytes,
                        fileURL: $0.document.fileURL
                    )
                },
                fileURLsByWorkspaceID: byID(\.document.fileURL),
                revisionsByWorkspaceID: byID(\.revisions),
                digestsByWorkspaceID: byID(\.document.contentDigest),
                healthByWorkspaceID: byID(\.health),
                catalogHealth: snapshot.health,
                catalogRevision: snapshot.catalogRevision,
                preferredActiveWorkspaceID: row.workspace.id,
                publicationSequence: snapshot.publicationSequence
            )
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

        /// Stores text the way the MCP `prompt` tool does. The window doesn't send it to the runtime.
        private func store(_ text: String, in tabID: UUID, of row: Row, by window: WindowState? = nil) {
            let manager = window?.workspaceManager ?? row.manager
            guard var tab = manager.composeTab(for: row.identity(tabID)) else { return XCTFail("\(row.label): no tab for \(text)") }
            tab.promptText = text
            XCTAssertTrue(manager.updateComposeTabStoredOnly(tab, inWorkspaceID: row.workspace.id), row.label)
            manager.showReplacedPrompt(of: tab, in: row.workspace.id)
        }

        /// Another writer changes the runtime's newest document and saves it, or only commits it to the journal
        /// if `writesFile` is false. With `marker` it also
        /// gives the workspace's search text that value, and this waits until the window has it.
        private func saveElsewhere(
            _ row: Row,
            thenShow marker: String? = nil,
            writesFile: Bool = true,
            _ change: (inout WorkspaceModel) -> Void
        ) async throws {
            let newest = try await runtimeWorkspace(row.workspace.id, in: row.stage.runtime)
            var workspace = newest.model
            change(&workspace)
            workspace.lastSearchQuery = marker ?? workspace.lastSearchQuery
            let (writer, revision) = (otherWriter(on: row.stage.runtime), newest.snapshot.revisions.workingRevision)
            let outcome = if writesFile {
                try await writer.save(workspace, fileURL: row.fileURL, expectedWorkspaceRevision: revision, expectedContentDigest: nil)
            } else {
                try await writer.replaceWorking(workspace, fileURL: row.fileURL, expectedWorkspaceRevision: revision)
            }
            XCTAssertEqual(outcome.disposition, .applied, row.label)
            guard let marker else { return }
            try await waitUntil("the window to get the other writer's \(marker)") {
                row.manager.workspace(withID: row.workspace.id)?.lastSearchQuery == marker
            }
        }

        /// Shows the window's Context Builder off the screen, with the cursor in its instructions.
        private func showContextBuilder(of window: WindowState) throws -> NSTextView {
            let host = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 800), styleMask: [.borderless], backing: .buffered, defer: false
            )
            host.isReleasedWhenClosed = false
            host.contentView = NSHostingView(rootView: ContextBuilderAgentView(
                viewModel: window.contextBuilderAgentViewModel,
                oracleViewModel: window.oracleViewModel,
                windowID: window.windowID,
                availableWidth: 600,
                openGeneratedAnswerChat: { _ in }
            ))
            addTeardownBlock { @MainActor in
                host.contentView = nil
                host.close()
            }
            host.contentView?.layoutSubtreeIfNeeded()
            func textViews(in view: NSView) -> [NSTextView] {
                (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
            }
            let editor = try XCTUnwrap(host.contentView.map(textViews)?.first { $0.isEditable })
            XCTAssertTrue(host.makeFirstResponder(editor))
            return editor
        }

        private func type(_ text: String, into editor: NSTextView) async {
            editor.insertText(text, replacementRange: editor.selectedRange())
            editor.window?.contentView?.layoutSubtreeIfNeeded()
            await finishQueuedMainWork()
        }

        // MARK: - Quit

        /// Runs `body` with a new window on a new runtime, and ends the quit it started.
        private func runQuitRow(
            _ label: String,
            firstTab: ComposeTabState? = nil,
            _ body: (Row) async throws -> Void
        ) async throws {
            defer { WindowStatesManager.shared.setTerminatingForTesting(false) }
            do {
                try await body(makeRow(label, on: makeStage(), firstTab: firstTab))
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
        @discardableResult
        private func makeWindowDisappear(_ window: WindowState) -> Task<Void, Never> {
            window.beginClose()
            window.workspaceManager.pollAndSaveState()
            WindowStatesManager.shared.unregisterWindowState(window)
            return Task { await window.tearDown() }
        }

        private struct AgentThatWritesWhenItIsStopped: HeadlessAgentProvider {
            let write: @MainActor () -> Void

            func streamAgentMessage(_: AgentMessage, runID _: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
                AsyncThrowingStream { $0.finish() }
            }

            func dispose() async {
                await write()
            }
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

        /// Another window saves "newer" into the second tab in every attempt of this window's next save, until the
        /// journal has this window's edit. Its commits don't reach this window before.
        private func refuseNextSave(in row: Row) {
            row.stage.window.stopDomainWorkspacePresentationBridgeForTesting()
            saveElsewhereDuringSaves(of: row) { workspace, _ in
                guard workspace.composeTabs[0].promptText == "First" else { return false }
                workspace.composeTabs[1].promptText = "newer"
                // The runtime doesn't take the same bytes twice.
                workspace.lastSearchQuery = UUID().uuidString
                return true
            }
        }

        /// Another writer changes the workspace just before this window sends it, in each attempt of a save for which
        /// `change` returns true.
        private func saveElsewhereDuringSaves(
            of row: Row,
            writesFile: Bool = true,
            _ change: @escaping @MainActor (inout WorkspaceModel, _ attempt: Int) -> Bool
        ) {
            var attempt = 0
            row.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, _ in
                guard workspaceID == row.workspace.id else { return }
                attempt += 1
                do {
                    var newest = try await self.runtimeWorkspace(workspaceID, in: row.stage.runtime).model
                    guard change(&newest, attempt) else { return }
                    try await self.saveElsewhere(row, writesFile: writesFile) { $0 = newest }
                } catch {
                    XCTFail("\(row.label): \(error)")
                }
            }
        }

        /// Holds what serializes agent starts in a workspace, as a running start does.
        private func holdAgentStart(in workspaceID: UUID, of window: WindowState) async throws -> WindowRestoreHold {
            let hold = WindowRestoreHold()
            addTeardownBlock { await hold.open() }
            Task {
                try await window.workspaceManager.withAgentSessionAdmission(workspaceID: workspaceID, admissionID: UUID()) {
                    await hold.enterAndWait(workspaceID: workspaceID)
                }
            }
            try await waitUntil("the agent start") { await hold.workspaceID != nil }
            return hold
        }

        private actor WriteCount {
            private(set) var count = 0

            func next() -> Int {
                count += 1
                return count
            }
        }

        private func setJournalFolder(of row: Row, isWritable: Bool) throws {
            let folder = try XCTUnwrap(journalURL(of: row)).deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: isWritable ? 0o755 : 0o555], ofItemAtPath: folder)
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
            try [row.fileURL, XCTUnwrap(journalURL(of: row), "\(row.label): the journal")].map { try Data(contentsOf: $0) }
        }

        private func journalURL(of row: Row) -> URL? {
            let files = FileManager.default.enumerator(at: row.stage.storage, includingPropertiesForKeys: nil)
            return files?.lazy.compactMap { $0 as? URL }.first {
                $0.pathComponents.suffix(2) == ["working-journals", "\(row.workspace.id.uuidString).json"]
            }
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

        /// Saves a workspace, damages its journal while nothing runs, and shows the workspace in a new window on a new
        /// runtime. Returns the journal from before the damage and the stored bytes from after it.
        private func reopenWithADamagedJournal(
            warningDelay: Duration
        ) async throws -> (row: Row, goodJournal: Data, stored: [Data]) {
            let saved = try await makeRow("Draft", on: makeStage())
            try await waitForACleanVersion(saved.manager)
            await makeWindowDisappear(saved.stage.window).value
            _ = await saved.stage.runtime.shutdown()
            let journal = try XCTUnwrap(journalURL(of: saved))
            let goodJournal = try Data(contentsOf: journal)
            try Data("{}".utf8).write(to: journal)
            let stored = try storedBytes(of: saved)

            let runtime = try await startDomainRuntime(on: saved.stage.storage)
            let window = await makeDomainRuntimeWindow(on: runtime)
            // A window opens on the first workspace by name, which is "Default", so no delay has started yet.
            window.workspaceManager.readOnlyWarningDelay = warningDelay
            try await switchWindow(window, to: saved.workspace.id)
            let stage = Stage(window: window, runtime: runtime, storage: saved.stage.storage, root: saved.stage.root)
            let row = Row(label: saved.label, stage: stage, workspace: saved.workspace, fileURL: saved.fileURL)
            return (row, goodJournal, stored)
        }

        /// Damages the workspace list and lets the runtime notice. The workspaces' own files stay fine.
        private func damageCatalog(of stage: Stage) async throws -> (file: URL, original: Data) {
            let catalog = try XCTUnwrap(stage.runtime.configuration.managedStateLocations.first {
                $0.lastPathComponent == DomainRuntimeStateFile.catalog.rawValue
            })
            let original = try Data(contentsOf: catalog)
            try Data("{}".utf8).write(to: catalog)
            let snapshot = await otherWriter(on: stage.runtime).reloadExternalChanges()
            XCTAssertEqual(snapshot.workspaces.first?.health, .writable)
            return (catalog, original)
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
