#if DEBUG
    import Combine
    import Foundation
    import MCP
    @_spi(TestSupport) @testable import RepoPromptApp
    import XCTest

    /// Activating a tab whose Agent session is saved on disk starts the session's persisted load.
    /// These tests cover what the transcript publishes while that load runs and after it ends: the
    /// saved rows, which state the pane shows, and Retry after a load that failed. Several start the
    /// load from a workspace switch while the prompt doesn't show a tab, then select the tab. They also
    /// cover the saved Auto Edit setting, which the session and the approval store share, and that a
    /// picked model is saved. The last group
    /// covers how MCP callers resume, list and clean up saved chats, and what they and archiving do with
    /// a chat that isn't loaded.
    @MainActor
    final class AgentTranscriptRestorationBindingTests: XCTestCase {
        private typealias SavedSelection = (agent: AgentProviderKind, modelRaw: String, effortRaw: String?)

        private static let waitTimeout: TimeInterval = 5
        /// Truncated JSON, so decoding the saved session fails.
        private static let unreadableFileBytes = Data(#"{"id": "#.utf8)
        /// What an archive says when it can't keep a tab's unsent message.
        private static let draftNotArchivedMessage =
            "The unsent message in this tab couldn't be saved, so the tab is still open. Try again, or send or clear the message first."

        func testSameTabSelectionAfterCompletedHydrationReappliesBindings() async throws {
            try await withSavedTabFixture { fixture in
                let viewModel = fixture.viewModel
                let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)

                let panesDuringSwitch = fixture.panes.entries.filter(\.isWorkspaceSwitchPending)
                XCTAssertFalse(panesDuringSwitch.isEmpty, "Precondition: the switch published the transcript.")
                XCTAssertEqual(
                    panesDuringSwitch.map(\.tabID),
                    Array(repeating: nil, count: panesDuringSwitch.count),
                    "Precondition: no tab was selected during the switch."
                )
                XCTAssertEqual(
                    panesDuringSwitch.map(\.pane),
                    Array(repeating: .restoring, count: panesDuringSwitch.count),
                    "With no tab selected, a pending switch describes the incoming workspace's saved tab."
                )

                fixture.gate.open()
                await held.producer.value
                // No tab is selected yet, so the creating activation is the only one. It clears the load
                // task and runs its post-load check before it finishes.
                await waitForActivations(1, in: fixture, description: "the creating activation finishes its persisted load")

                XCTAssertTrue(held.session.hasLoadedPersistedState, "Precondition: hydration completed.")
                XCTAssertNil(fixture.prompt.activeComposeTabID, "Precondition: no tab was selected during hydration.")
                XCTAssertEqual(held.session.items.map(\.id), [fixture.savedRowID], "Precondition: hydration loaded the saved row.")
                XCTAssertEqual(viewModel.activeTranscriptPresentation.workingRows.map(\.id), [], "Precondition: nothing published rows.")
                XCTAssertEqual(viewModel.activeTranscriptPresentation.visibleRows.map(\.id), [], "Precondition: nothing published rows.")
                XCTAssertEqual(viewModel.activeSessionLoadInProgressTabID, fixture.tabID, "Precondition: the tab is still marked loading.")
                XCTAssertEqual(fixture.gate.entryCount, 1, "Precondition: one persisted load started.")

                await fixture.prompt.switchComposeTab(fixture.tabID)

                assertSavedTranscriptPublished(fixture, held)
                // The session is loaded before its rows are published, so a pane that read only the
                // loaded flag would show the new-chat screen in between.
                let tabPanes = fixture.panes.panes(for: fixture.tabID)
                XCTAssertTrue(
                    tabPanes == [.transcript] || tabPanes == [.restoring, .transcript],
                    "Panes published for the tab: \(tabPanes)"
                )
            }
        }

        func testSameTabSelectionDuringHydrationJoinsLoadAndPublishesBindings() async throws {
            try await withSavedTabFixture { fixture in
                let viewModel = fixture.viewModel
                let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)

                await fixture.prompt.switchComposeTab(fixture.tabID)

                XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.tabID, "Precondition: the prompt selected the tab.")
                XCTAssertEqual(viewModel.currentTabID, fixture.tabID, "Precondition: the prompt selected the tab.")
                XCTAssertTrue(viewModel.sessions[fixture.tabID] === held.session, "Precondition: the selection kept the session.")
                XCTAssertEqual(held.session.persistentSessionBindingIdentity, held.binding, "Precondition: the selection kept the binding.")
                XCTAssertEqual(held.session.persistedLoadTask, held.producer, "Precondition: the held load is still the session's load.")
                XCTAssertEqual(fixture.gate.entryCount, 1, "Precondition: the selection started no second load.")
                XCTAssertFalse(viewModel.activeTranscriptPresentation.bindingsHydrated, "Precondition: the transcript shows loading.")
                XCTAssertEqual(viewModel.activeTranscriptPresentation.workingRows.map(\.id), [], "Precondition: the transcript shows loading.")
                XCTAssertEqual(viewModel.activeTranscriptPresentation.visibleRows.map(\.id), [], "Precondition: the transcript shows loading.")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.currentTabID, fixture.tabID)
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .restoring)

                fixture.gate.open()
                await held.producer.value
                // A joining activation can publish before the creating one clears the load task, so
                // the load-task assertion below waits for both activations.
                await waitForActivations(
                    2,
                    in: fixture,
                    description: "the workspace-switch activation and the selection's activation of the tab both finish"
                )

                let generations = fixture.recorder.generations
                XCTAssertEqual(generations.count, 2, "Finished activations of the tab, by generation: \(generations)")
                XCTAssertEqual(Set(generations).count, generations.count, "Finished activations of the tab, by generation: \(generations)")
                assertSavedTranscriptPublished(fixture, held)
                XCTAssertEqual(fixture.panes.panes(for: fixture.tabID), [.restoring, .transcript])
            }
        }

        /// The tab is selected while its load is held, and either activation can finish last. Each
        /// case checks the pane after both finish.
        func testFinishedLoadWithoutMessagesShowsWhy() async throws {
            let cases: [(label: String, savedFile: SavedFile, expectedPane: AgentTranscriptPanePresentation)] = [
                ("saved chat without messages", .empty, .welcome),
                ("no saved file", .missing, .welcome),
                ("unreadable saved file", .unreadable, .unavailable),
                ("saved file in a folder that can't be searched", .unsearchable, .unavailable)
            ]
            for testCase in cases {
                try await withSavedTabFixture(savedFile: testCase.savedFile, savedUnderPreviousName: testCase.savedFile == .unsearchable) { fixture in
                    if testCase.savedFile == .unsearchable {
                        _ = try registerOriginalFolder(fixture, copying: nil)
                    }
                    let viewModel = fixture.viewModel
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    await fixture.prompt.switchComposeTab(fixture.tabID)
                    XCTAssertEqual(fixture.gate.entryCount, 1, "Precondition: the selection started no second load. \(testCase.label)")
                    // The file exists, but looking it up fails without search permission on its folder.
                    let folderPath = fixture.savedFileURL.deletingLastPathComponent().path
                    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folderPath) }
                    if testCase.savedFile == .unsearchable {
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folderPath)
                    }

                    fixture.gate.open()
                    await held.producer.value
                    await waitForActivations(
                        2,
                        in: fixture,
                        description: "both activations of the tab finish: \(testCase.label)"
                    )

                    let transcriptUI = viewModel.ui.transcript.snapshot
                    XCTAssertEqual(transcriptUI.currentTabID, fixture.tabID, testCase.label)
                    XCTAssertEqual(transcriptUI.panePresentation, testCase.expectedPane, testCase.label)
                    XCTAssertEqual(transcriptUI.presentation.visibleRows.map(\.id), [], testCase.label)
                    XCTAssertNil(viewModel.activeSessionLoadInProgressTabID, testCase.label)

                    guard testCase.savedFile == .unreadable else { return }
                    // An error row and then Clear Chat change the chat's items, but its saved file is
                    // still unread. The row isn't published, and the pane keeps saying so.
                    held.session.appendItem(AgentChatItem(id: UUID(), timestamp: Date(), kind: .error, text: "Provider error"))
                    viewModel.updateBindingsFromSession(held.session)
                    XCTAssertEqual(viewModel.ui.transcript.snapshot.presentation.visibleRows.map(\.id), [], "An unloaded chat's rows aren't published.")
                    XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable, "With the error row")
                    viewModel.clearChat(tabID: fixture.tabID)
                    // Clear Chat schedules a save, which this test doesn't cover.
                    held.session.saveDebounceTask?.cancel()
                    XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable, "After Clear Chat")
                }
            }
        }

        func testRetryLoadsTheChatOnceItsFileIsReadable() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the first load finishes")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable, "Precondition: the load failed.")

                viewModel.retryTranscriptRestoration(tabID: tabID)
                await waitForActivations(2, in: fixture, description: "Retry of the unreadable file finishes")
                XCTAssertEqual(fixture.gate.entryCount, 2, "Retry loaded the file again.")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable)
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(
                    try Data(contentsOf: fixture.savedFileURL),
                    Self.unreadableFileBytes,
                    "Showing the failure, Retry, and a save must leave the unreadable file alone."
                )

                // A file moved aside during a repair isn't a new chat: the failure stands, and an
                // edit made before the next Retry isn't saved over the file once it's back.
                try FileManager.default.removeItem(at: fixture.savedFileURL)
                viewModel.retryTranscriptRestoration(tabID: tabID)
                await waitForActivations(3, in: fixture, description: "Retry with the file moved aside finishes")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable, "Retry with the file moved aside")
                try fixture.savedFileBytes.write(to: fixture.savedFileURL)
                let nameBeforeRetry = "Renamed before Retry"
                viewModel.renameSession(tabID: tabID, to: nameBeforeRetry)
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes, "A save before Retry reads the repaired file")

                viewModel.retryTranscriptRestoration(tabID: tabID)
                viewModel.retryTranscriptRestoration(tabID: tabID)
                await waitForActivations(4, in: fixture, description: "Retry of the repaired file finishes")
                // Every load above, with one load shared by both of the last two Retry calls.
                assertSavedTranscriptPublished(fixture, held, expectedLoadCount: 4)
                await viewModel.flushSave(for: tabID)
                try await assertFileHoldsSavedRow(fixture, named: nameBeforeRetry)
            }
        }

        /// A deep-link route moves the session's binding transition before it reads its own file, so
        /// a load already running for the same link can no longer apply its payload. That load must
        /// still end in a state the user can act on.
        func testLoadInvalidatedByRefusedRouteOffersRetry() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let held = try await activateSelectedTabAndHoldPreparation(fixture)

                let routeResult = await viewModel.activateRoutedAgentSession(
                    tabID: fixture.tabID,
                    sessionID: UUID(),
                    workspace: fixture.workspace
                )
                XCTAssertEqual(routeResult, .sessionNotFound, "Precondition: the route found no saved chat.")
                XCTAssertEqual(held.session.persistentSessionBindingIdentity, held.binding, "Precondition: the route kept the link.")

                fixture.gate.open()
                await held.producer.value
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                XCTAssertFalse(held.session.hasLoadedPersistedState, "Precondition: the route invalidated the held load.")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.currentTabID, fixture.tabID)
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable)

                viewModel.retryTranscriptRestoration(tabID: fixture.tabID)
                await waitForActivations(2, in: fixture, description: "Retry finishes")
                assertSavedTranscriptPublished(fixture, held, expectedLoadCount: 2)
            }
        }

        /// The session and the approval store hold the saved setting when the load returns, and a later
        /// change by the user replaces it in both.
        func testLoadedChatAutoEditSettingReachesTheApprovalStoreAndAUserChangeReplacesIt() async throws {
            for (globalDefault, saved) in [(true, false), (false, true)] {
                let label = "global default \(globalDefault), saved \(saved)"
                try await withGlobalAutoEditDefault(globalDefault) {
                    try await withSavedTabFixture(savedAutoEditEnabled: saved) { fixture in
                        let viewModel = fixture.viewModel
                        let store = viewModel.applyEditsApprovalStore
                        let scope = viewModel.applyEditsScope(for: fixture.tabID)
                        let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                        try await waitForStartingApprovalSync(held)
                        let storedBeforeLoad = await store.autoEditEnabled(for: scope)
                        XCTAssertEqual(storedBeforeLoad, globalDefault, "Precondition: the store holds the starting value. \(label)")

                        fixture.gate.open()
                        await held.producer.value

                        XCTAssertTrue(held.session.hasLoadedPersistedState, "Precondition: hydration completed. \(label)")
                        let storedAfterLoad = await store.autoEditEnabled(for: scope)
                        XCTAssertEqual(storedAfterLoad, saved, "The approval store holds the saved setting. \(label)")
                        try await waitForSessionAutoEdit(held, saved, "the session holds the saved setting. \(label)")

                        await fixture.prompt.switchComposeTab(fixture.tabID)
                        viewModel.setAutoEditEnabled(!saved)
                        try await waitUntil("the user's change reaches the store and the session. \(label)") {
                            let stored = await store.autoEditEnabled(for: scope)
                            return stored == !saved && held.session.autoEditEnabled == !saved
                        }
                    }
                }
            }
        }

        /// MCP control keeps Auto Edit on for its run. A load that finishes while control holds the
        /// chat leaves that in place on the session and in the store, and makes the saved setting the
        /// one control restores.
        func testLoadUnderMCPControlKeepsAutoEditOnAndControlRestoresTheSavedSetting() async throws {
            try await withGlobalAutoEditDefault(true) {
                try await withSavedTabFixture(savedAutoEditEnabled: false) { fixture in
                    let viewModel = fixture.viewModel
                    let store = viewModel.applyEditsApprovalStore
                    let scope = viewModel.applyEditsScope(for: fixture.tabID)
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    let sessionID = held.binding.sessionID
                    try await waitForStartingApprovalSync(held)
                    XCTAssertTrue(held.session.autoEditEnabled, "Precondition: the tab started with the global default.")

                    // Control is already active when this load finishes. Real activation would join a
                    // held load, so the test installs the state activation leaves.
                    let registration = await AgentRunSessionStore.register(sessionID: sessionID)
                    held.session.mcpControlContext = AgentModeViewModel.AgentMCPControlContext(
                        sessionID: sessionID,
                        activationID: UUID(),
                        registration: registration,
                        currentEpoch: nil,
                        preparedEpoch: nil,
                        pendingEpochTransition: nil,
                        originatingConnectionID: nil,
                        interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
                        suppressUserNotifications: true,
                        forceAutoEditEnabled: true,
                        autoEditEnabledBeforeOverride: true,
                        taskLabelKind: nil
                    )

                    fixture.gate.open()
                    await held.producer.value

                    XCTAssertTrue(held.session.hasLoadedPersistedState, "Precondition: hydration completed.")
                    XCTAssertTrue(held.session.autoEditEnabled, "Auto Edit stays on while MCP control holds the chat.")
                    XCTAssertFalse(held.session.userAutoEditEnabled, "The user's own setting is the saved one.")
                    let storedUnderControl = await store.autoEditEnabled(for: scope)
                    XCTAssertTrue(storedUnderControl, "The approval store keeps Auto Edit on while MCP control holds the chat.")

                    await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)

                    XCTAssertNil(held.session.mcpControlContext, "Precondition: control ended.")
                    let storedAfterControl = await store.autoEditEnabled(for: scope)
                    XCTAssertFalse(storedAfterControl, "The approval store holds the saved setting after control.")
                    try await waitForSessionAutoEdit(held, false, "the session holds the saved setting after control")
                }
            }
        }

        /// A handoff from a chat under MCP control gives the new chat the user's own Auto Edit
        /// setting. The source keeps control's value until control ends.
        func testHandoffUnderMCPControlGivesTheNewChatTheUsersOwnAutoEditSetting() async throws {
            try await withGlobalAutoEditDefault(false) {
                try await withSavedTabFixture(savedAutoEditEnabled: false) { fixture in
                    let viewModel = fixture.viewModel
                    let store = viewModel.applyEditsApprovalStore
                    let sourceScope = viewModel.applyEditsScope(for: fixture.tabID)
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    let sourceSessionID = held.binding.sessionID
                    try await waitForStartingApprovalSync(held)
                    fixture.gate.open()
                    await held.producer.value
                    await fixture.prompt.switchComposeTab(fixture.tabID)
                    try await viewModel.mcpActivateControlContext(
                        forTabID: fixture.tabID,
                        sessionID: sourceSessionID,
                        originatingConnectionID: nil,
                        markSessionAsMCPOriginated: false
                    )
                    let storedForSourceUnderControl = await store.autoEditEnabled(for: sourceScope)
                    XCTAssertTrue(storedForSourceUnderControl, "Precondition: control holds Auto Edit on for the source.")

                    let destinationTabID = try await viewModel.prepareHandoffToNewTab(
                        upToItemID: fixture.savedRowID,
                        destinationAgent: held.session.selectedAgent,
                        destinationModelRaw: held.session.selectedModelRaw,
                        destinationReasoningEffortRaw: held.session.selectedReasoningEffortRaw
                    )

                    let storedForSource = await store.autoEditEnabled(for: sourceScope)
                    XCTAssertTrue(storedForSource, "Control still holds Auto Edit on for the source.")
                    let destination = viewModel.session(for: destinationTabID)
                    let destinationScope = viewModel.applyEditsScope(for: destinationTabID)
                    let storedForDestination = await store.autoEditEnabled(for: destinationScope)
                    XCTAssertFalse(storedForDestination, "The approval store holds the new chat's setting.")
                    XCTAssertFalse(destination.autoEditEnabled, "The new chat has the user's own setting.")
                    // The save the handoff scheduled can already be running, and a flush then leaves the write to it.
                    await viewModel.flushSave(for: destinationTabID)
                    try await waitUntil("the new chat's save completes") { !destination.isDirty }
                    let destinationSessionID = try XCTUnwrap(destination.activeAgentSessionID)
                    let saved = try await AgentSessionDataService.shared.loadAgentSession(
                        id: destinationSessionID,
                        for: fixture.workspace
                    )
                    XCTAssertEqual(saved?.autoEditEnabled, false, "The new chat's file holds its setting.")

                    await viewModel.mcpDeactivateControlContext(sessionID: sourceSessionID, cleanupSessionStore: true)
                }
            }
        }

        /// A save while MCP control holds a chat writes the user's own Auto Edit setting to the
        /// chat's file and its sidebar entry, so the chat loads with that setting after control ends.
        func testSaveUnderMCPControlWritesTheUsersOwnAutoEditSetting() async throws {
            try await withGlobalAutoEditDefault(false) {
                try await withSavedTabFixture(savedAutoEditEnabled: false) { fixture in
                    let viewModel = fixture.viewModel
                    let store = viewModel.applyEditsApprovalStore
                    let scope = viewModel.applyEditsScope(for: fixture.tabID)
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    let sessionID = held.binding.sessionID
                    try await waitForStartingApprovalSync(held)
                    fixture.gate.open()
                    await held.producer.value
                    try await viewModel.mcpActivateControlContext(
                        forTabID: fixture.tabID,
                        sessionID: sessionID,
                        originatingConnectionID: nil,
                        markSessionAsMCPOriginated: false
                    )
                    XCTAssertTrue(held.session.autoEditEnabled, "Precondition: control holds Auto Edit on.")

                    held.session.isDirty = true
                    await viewModel.flushSave(for: fixture.tabID)

                    XCTAssertFalse(held.session.isDirty, "Precondition: the save completed.")
                    let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.workspace)
                    XCTAssertEqual(saved?.autoEditEnabled, false, "The file holds the user's own setting.")
                    XCTAssertEqual(viewModel.sessionIndex[sessionID]?.autoEditEnabled, false, "The sidebar entry holds the user's own setting.")

                    await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
                    held.session.hasLoadedPersistedState = false
                    _ = await viewModel.ensureSessionReady(tabID: fixture.tabID)

                    XCTAssertEqual(fixture.gate.entryCount, 2, "Precondition: the chat was read from disk again.")
                    let storedAfterReload = await store.autoEditEnabled(for: scope)
                    XCTAssertFalse(storedAfterReload, "The approval store holds the user's own setting after the reload.")
                    try await waitForSessionAutoEdit(held, false, "the session holds the user's own setting after the reload")
                }
            }
        }

        /// An Auto Edit switch the user makes while the chat loads is the setting the chat has once
        /// the load returns, and the next save writes it to the file. The switch alone doesn't save
        /// the chat before its rows are loaded.
        func testAutoEditSwitchWhileTheChatLoadsIsTheSettingTheChatKeeps() async throws {
            try await withGlobalAutoEditDefault(true) {
                try await withSavedTabFixture(savedAutoEditEnabled: true) { fixture in
                    let viewModel = fixture.viewModel
                    let store = viewModel.applyEditsApprovalStore
                    let scope = viewModel.applyEditsScope(for: fixture.tabID)
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    try await waitForStartingApprovalSync(held)
                    await fixture.prompt.switchComposeTab(fixture.tabID)

                    viewModel.setAutoEditEnabled(false)
                    try await waitUntil("the switch reaches the store and the session") {
                        let stored = await store.autoEditEnabled(for: scope)
                        return !stored && !held.session.autoEditEnabled
                    }
                    XCTAssertFalse(held.session.hasLoadedPersistedState, "Precondition: the read is still held.")
                    let bytesBeforeLoad = try Data(contentsOf: fixture.savedFileURL)
                    await viewModel.flushSave(for: fixture.tabID)
                    XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), bytesBeforeLoad, "The file waits for the load.")
                    fixture.gate.open()
                    await held.producer.value

                    XCTAssertTrue(held.session.hasLoadedPersistedState, "Precondition: hydration completed.")
                    let storedAfterLoad = await store.autoEditEnabled(for: scope)
                    XCTAssertFalse(storedAfterLoad, "The approval store keeps the user's switch.")
                    try await waitForSessionAutoEdit(held, false, "the session keeps the user's switch")
                    try await waitUntil("a save after the load completes") { !held.session.isDirty }
                    let saved = try await AgentSessionDataService.shared.loadAgentSession(
                        id: held.binding.sessionID,
                        for: fixture.workspace
                    )
                    XCTAssertEqual(saved?.autoEditEnabled, false, "The file holds the user's switch.")
                    XCTAssertEqual(saved?.transcript?.turns.count, 1, "The file keeps the saved row.")
                }
            }
        }

        /// A linked chat that has no file yet keeps an Auto Edit switch the user makes while the lookup
        /// runs, and its first file holds it.
        func testAutoEditSwitchDuringTheLookupOfAChatWithoutAFileIsSaved() async throws {
            try await withGlobalAutoEditDefault(true) {
                try await withSavedTabFixture(savedAutoEditEnabled: true) { fixture in
                    let viewModel = fixture.viewModel
                    let held = try await activateTabFromWorkspaceSwitchAndHoldPreparation(fixture)
                    try await waitForStartingApprovalSync(held)
                    await fixture.prompt.switchComposeTab(fixture.tabID)
                    try FileManager.default.removeItem(at: fixture.savedFileURL)

                    viewModel.setAutoEditEnabled(false)
                    try await waitForSessionAutoEdit(held, false, "the switch reaches the session")
                    fixture.gate.open()
                    await held.producer.value

                    try await waitUntil("the chat is saved") {
                        FileManager.default.fileExists(atPath: fixture.savedFileURL.path)
                    }
                    let saved = try await AgentSessionDataService.shared.loadAgentSession(
                        id: held.binding.sessionID,
                        for: fixture.workspace
                    )
                    XCTAssertEqual(saved?.autoEditEnabled, false, "The file holds the user's switch.")
                }
            }
        }

        /// A deep link to a tab whose saved chat can't be read is refused, whether or not the link
        /// names the chat. Reporting success would say the chat opened, and the window would read the
        /// file a second time.
        func testDeepLinkToAnUnreadableChatIsRefused() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                _ = try await activateSelectedTabAndFailLoad(fixture)
                let linkedSessionID = try XCTUnwrap(fixture.workspace.composeTabs.first?.activeAgentSessionID)

                for sessionID in [linkedSessionID, nil] {
                    let routeResult = await fixture.viewModel.activateRoutedAgentSession(
                        tabID: fixture.tabID,
                        sessionID: sessionID,
                        workspace: fixture.workspace
                    )
                    XCTAssertEqual(routeResult, .sessionNotFound, "The link names the chat: \(sessionID != nil)")
                }
            }
        }

        /// A chat that couldn't be loaded shows its own attachments and agent in the composer, not
        /// those of the tab selected before it, and a change to its attachments shows at once.
        func testUnloadedChatShowsItsOwnComposer() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let unloaded = try await activateSelectedTabAndFailLoad(fixture).session
                @MainActor func assertComposer(shows session: AgentModeViewModel.TabSession, tags: [String], _ step: String) {
                    let props = viewModel.ui.composer.props
                    XCTAssertEqual(props.currentTabID, session.tabID, step)
                    XCTAssertEqual(props.attachments.taggedFileAttachments.map(\.relativePath), tags, step)
                    XCTAssertEqual(props.selectedAgent, session.selectedAgent, step)
                    XCTAssertEqual(props.selectedModelRaw, session.selectedModelRaw, step)
                }

                let createdTabID = await viewModel.createAndActivateSessionTab()
                let otherTabID = try XCTUnwrap(createdTabID, "Precondition: a second tab exists.")
                let other = try XCTUnwrap(viewModel.sessions[otherTabID], "Precondition: the second tab has a session.")
                other.selectedAgent = unloaded.selectedAgent == .codexExec ? .claudeCode : .codexExec
                other.selectedModelRaw = viewModel.defaultModelRaw(for: other.selectedAgent)
                viewModel.addPendingTaggedFile(tabID: otherTabID, relativePath: "Sources/Other.swift")
                assertComposer(shows: other, tags: ["Sources/Other.swift"], "Precondition: the second tab's composer")

                fixture.gate.close()
                await fixture.prompt.switchComposeTab(fixture.tabID)
                try await waitUntil("selecting the unreadable chat starts its load again") { fixture.gate.entryCount == 2 }
                assertComposer(shows: unloaded, tags: [], "The chat is loading")
                fixture.gate.open()
                await waitForActivations(2, in: fixture, description: "the second load finishes")
                XCTAssertFalse(unloaded.isSavedChatLoaded, "Precondition: the chat still isn't loaded.")
                assertComposer(shows: unloaded, tags: [], "The load failed")

                viewModel.addPendingTaggedFile(tabID: fixture.tabID, relativePath: "Sources/Unloaded.swift")
                assertComposer(shows: unloaded, tags: ["Sources/Unloaded.swift"], "A tag is added")
                let tag = try XCTUnwrap(unloaded.pendingTaggedFileAttachments.first)
                viewModel.removePendingTaggedFile(tabID: fixture.tabID, attachmentID: tag.id)
                assertComposer(shows: unloaded, tags: [], "The tag is removed")

                await fixture.prompt.switchComposeTab(otherTabID)
                assertComposer(shows: other, tags: ["Sources/Other.swift"], "The second tab is selected again")
            }
        }

        /// A chat that loads while its provider isn't connected keeps its model and effort, and its next
        /// save writes them back.
        func testChatLoadedWhileItsProviderIsDisconnectedKeepsItsModel() async throws {
            let cases: [SavedSelection] = [
                (.claudeCode, "claude-sonnet-5-6:high", nil),
                (.codexExec, "gpt-6.2-sol", "high")
            ]
            for saved in cases {
                let label = saved.agent.rawValue
                try await withSavedTabFixture(savedSelection: saved) { fixture in
                    let viewModel = fixture.viewModel
                    viewModel.test_agentAvailabilityContextOverride = .init(
                        claudeCodeAvailable: saved.agent != .claudeCode,
                        codexAvailable: saved.agent != .codexExec,
                        openCodeAvailable: false
                    )
                    // The chat loads without its tab on screen. Teardown waits for the tab's activation
                    // after each load that the gate counts, and this one has none.
                    viewModel.test_beforePersistedHydrationPrepare = nil
                    let session = await viewModel.ensureSessionReady(tabID: fixture.tabID)
                    XCTAssertTrue(session.isSavedChatLoaded, "Precondition: the chat is loaded. \(label)")
                    XCTAssertEqual(session.selectedAgent, saved.agent, label)
                    XCTAssertEqual(session.selectedModelRaw, saved.modelRaw, label)
                    XCTAssertEqual(session.selectedReasoningEffortRaw, saved.effortRaw, label)

                    session.isDirty = true
                    await viewModel.flushSave(for: fixture.tabID)
                    let file = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: fixture.workspace)
                    XCTAssertEqual(file?.agentModel, saved.modelRaw, label)
                    XCTAssertEqual(file?.agentReasoningEffort, saved.effortRaw, label)
                }
            }
        }

        /// An unsent handoff keeps its provider and model while the provider is disconnected, whether or
        /// not another one is connected. Until the reconnect, its send refuses and says what to do.
        func testUnsentHandoffKeepsItsSelectionWhileItsProviderIsDisconnected() async throws {
            let modelRaw = "claude-sonnet-5-6:high"
            let refusals = [
                (true, "Claude Code is not connected. Pick another provider in the model menu, or connect it in Settings."),
                (false, "Connect a CLI provider in Settings before starting Agent Mode.")
            ]
            for (codexIsConnected, refusal) in refusals {
                let label = "Codex connected: \(codexIsConnected)"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    _ = try await loadSavedChat(fixture)
                    try await setClaudeCode(connected: true, codexIsConnected: codexIsConnected, in: fixture)
                    let tabID = try await viewModel.prepareHandoffToNewTab(
                        upToItemID: fixture.savedRowID,
                        destinationAgent: .claudeCode,
                        destinationModelRaw: modelRaw,
                        destinationReasoningEffortRaw: nil
                    )
                    let handoff = try XCTUnwrap(viewModel.sessions[tabID], label)
                    XCTAssertEqual(viewModel.currentTabID, tabID, "Precondition: the handoff is on screen. \(label)")

                    try await setClaudeCode(connected: false, codexIsConnected: codexIsConnected, in: fixture)
                    XCTAssertEqual(handoff.selectedAgent, .claudeCode, label)
                    XCTAssertEqual(handoff.selectedModelRaw, modelRaw, label)
                    XCTAssertEqual(viewModel.submitUserTurn(text: "go", tabID: tabID), .blocked(message: refusal), label)
                    XCTAssertEqual(viewModel.ui.composer.props.unavailableSelectedAgentMessage, refusal, label)

                    try await setClaudeCode(connected: true, codexIsConnected: codexIsConnected, in: fixture)
                    let props = viewModel.ui.composer.props
                    XCTAssertTrue(props.canSendWithCurrentProvider, label)
                    XCTAssertEqual(props.selectedAgent, .claudeCode, label)
                    XCTAssertEqual(props.selectedModelRaw, modelRaw, label)
                }
            }
        }

        /// A new chat whose provider isn't connected moves to one that is, but only while the chat is
        /// untouched. A chat with typed text stays where it is.
        func testOnlyAnUntouchedNewChatMovesToAConnectedProvider() async throws {
            let kimi = AgentModel.kimiCode.rawValue
            try await withSavedTabFixture(selectsTab: true, savedSelection: (.kimiCode, kimi, nil)) { fixture in
                let viewModel = fixture.viewModel
                try await setClaudeCode(connected: false, in: fixture)
                _ = try await loadSavedChat(fixture)
                for (text, expectedAgent) in [("Not sent yet", AgentProviderKind.kimiCode), ("", .claudeCode)] {
                    let createdTabID = await viewModel.createAndActivateSessionTab()
                    let tabID = try XCTUnwrap(createdTabID, text)
                    let chat = try XCTUnwrap(viewModel.sessions[tabID], text)
                    XCTAssertEqual(chat.selectedAgent, .kimiCode, "Precondition: a new chat takes the provider on screen.")
                    viewModel.storeEditorDraftText(for: tabID, text)

                    try await setClaudeCode(connected: true, in: fixture)
                    XCTAssertEqual(chat.selectedAgent, expectedAgent, "Typed: \"\(text)\"")
                    try await setClaudeCode(connected: false, in: fixture)
                }
            }
        }

        /// "+" creates the chat and its tab together, so the chat has no file to read. Its pane goes
        /// straight to the new-chat screen: a pass through the loading state would flash on every
        /// new chat.
        func testNewChatShowsWelcomeWithoutALoad() async throws {
            try await withSavedTabFixture { fixture in
                let viewModel = fixture.viewModel
                viewModel.setAgentModeActive(true)
                await viewModel.test_waitForSessionListCacheRefresh()

                let createdTabID = await viewModel.createAndActivateSessionTab()

                let newTabID = try XCTUnwrap(createdTabID, "Precondition: \"+\" created a tab.")
                XCTAssertEqual(viewModel.currentTabID, newTabID, "Precondition: the new tab is selected.")
                let session = try XCTUnwrap(viewModel.sessions[newTabID], "Precondition: the new tab has a session.")
                XCTAssertNotNil(session.persistentSessionBindingIdentity, "Precondition: the new chat is linked.")
                XCTAssertTrue(session.hasLoadedPersistedState)
                XCTAssertNil(session.persistedLoadTask)
                XCTAssertEqual(fixture.gate.entryCount, 0, "No load starts for a chat that has no file.")
                XCTAssertEqual(fixture.panes.panes(for: newTabID), [.welcome])
            }
        }

        /// The workspace value that reaches the handler names the tab that was selected when the switch
        /// began. A tab picked since then has no other activation, because the switch deferred it, so
        /// the handler loads that one. Loading the named tab would leave the picked tab on the loading
        /// pane for good.
        func testSwitchHandlerLoadsTheTabSelectedNow() async throws {
            try await withSavedTabFixture { fixture in
                let viewModel = fixture.viewModel
                let manager = fixture.window.workspaceManager
                let namedTabID = UUID()
                let workspaceIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[workspaceIndex].composeTabs.append(
                    ComposeTabState(id: namedTabID, name: "Named by the workspace value", activeAgentSessionID: UUID())
                )
                var workspaceValue = manager.workspaces[workspaceIndex]
                workspaceValue.activeComposeTabID = namedTabID

                viewModel.setAgentModeActive(true)
                // The prompt shows no tab here, so the override stands for the user's later pick.
                viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                defer { viewModel.test_setCurrentTabIDOverride(nil) }

                let owner = viewModel.test_receiveWorkspaceSwitchNotification(workspaceValue)
                await viewModel.test_handleWorkspaceSwitch(workspaceValue, owner: owner)
                await fulfillment(of: [fixture.gate.firstEntry], timeout: Self.waitTimeout)

                XCTAssertNil(viewModel.sessions[namedTabID], "The handler activated the tab the workspace value names.")
                _ = try await heldActivation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the selected tab's load finishes")

                let transcriptUI = viewModel.ui.transcript.snapshot
                XCTAssertEqual(transcriptUI.currentTabID, fixture.tabID)
                XCTAssertEqual(transcriptUI.panePresentation, .transcript)
                XCTAssertEqual(transcriptUI.presentation.visibleRows.map(\.id), [fixture.savedRowID])
                XCTAssertEqual(fixture.gate.entryCount, 1, "Only the selected tab's chat was loaded.")
            }
        }

        /// A switch that is cancelled before it commits never runs the switch handler. A tab with a
        /// saved chat that was picked while that switch was pending is deferred, so the end of the
        /// switch has to load it. Without that, its pane says it is restoring and nothing loads.
        func testTabSelectedDuringACancelledSwitchLoadsItsChat() async throws {
            try await withSavedTabFixture { fixture in
                let viewModel = fixture.viewModel
                let manager = fixture.window.workspaceManager
                let target = manager.createWorkspace(
                    name: "Cancelled switch target",
                    repoPaths: fixture.workspace.repoPaths,
                    ephemeral: true
                )
                viewModel.setAgentModeActive(true)
                await viewModel.test_waitForSessionListCacheRefresh()

                var switchTask: Task<WorkspaceSwitchResult, Never>?
                var phaseOfSelection: WorkspaceSwitchPhase?
                manager.setWorkspaceSwitchPhaseDidChangeHandlerForTesting { phase in
                    // The first phase after preparation comes before the switch unloads any roots,
                    // so cancelling here leaves the previous workspace as it was.
                    guard phaseOfSelection == nil else { return }
                    phaseOfSelection = phase
                    XCTAssertTrue(manager.isSwitchingWorkspace, "Precondition: the switch is pending.")
                    fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                        fixture.workspace.composeTabs,
                        activeComposeTabID: fixture.tabID
                    )
                    switchTask?.cancel()
                }
                defer { manager.setWorkspaceSwitchPhaseDidChangeHandlerForTesting(nil) }
                let task = Task { @MainActor in
                    await manager.switchWorkspace(to: target, saveState: false, reason: "agentTranscriptRestorationBindingTests")
                }
                switchTask = task

                let result = await task.value

                XCTAssertEqual(phaseOfSelection, .loadingTargetWorkspace, "Precondition: the hook ran during the switch.")
                XCTAssertFalse(result.didSwitch, "Precondition: the switch was cancelled. \(String(describing: result))")
                XCTAssertEqual(manager.activeWorkspaceID, fixture.workspace.id, "Precondition: the previous workspace is still active.")
                XCTAssertFalse(manager.isSwitchingWorkspace, "Precondition: the switch ended.")
                XCTAssertFalse(viewModel.hasPendingWorkspaceSwitchDiscard, "Precondition: the switch handler never ran.")
                XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.tabID, "Precondition: the tab stayed selected.")

                await fulfillment(of: [fixture.gate.firstEntry], timeout: Self.waitTimeout)
                let held = try await heldActivation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the selected tab's load finishes")

                assertSavedTranscriptPublished(fixture, held)
                XCTAssertEqual(fixture.recorder.generations.count, 1, "The tab was activated once.")
            }
        }

        /// While Agent Mode is hidden, a late activation for a tab that is no longer selected can
        /// replace the deferred tab. Showing Agent Mode has to load the tab on screen. The other tab
        /// can't publish, so loading it instead would leave the pane restoring for good.
        func testShowingAgentModeLoadsTheTabOnScreen() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                NotificationCenter.default.post(
                    name: .activeComposeTabChanged,
                    object: nil,
                    userInfo: ["windowID": fixture.window.windowID, "tabID": UUID()]
                )

                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the tab on screen finishes loading")

                assertSavedTranscriptPublished(fixture, held)
            }
        }

        // After a failed load the session in memory holds less than the saved file, so no save may
        // write it until a load succeeds: not after a refused message, a rename, or Clear Chat. The
        // refused send has no side effects, even with a new worktree chosen for the first turn.

        /// Creates the folder that carries the workspace's current name, and returns where the chat's file goes in it.
        /// The file exists only if `bytes` are given.
        private func registerOriginalFolder(_ fixture: SavedTabFixture, copying bytes: Data?) throws -> URL {
            let root = fixture.savedFileURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let directory = root.appendingPathComponent(WorkspaceDirectoryName.directoryName(name: fixture.workspace.name, id: fixture.workspace.id))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(fixture.workspace).write(to: directory.appendingPathComponent("workspace.json"))
            let file = directory.appendingPathComponent("AgentSessions", isDirectory: true).appendingPathComponent(fixture.savedFileURL.lastPathComponent)
            if let bytes {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: file)
            }
            return file
        }

        /// Opening a tab saves the workspace, which asks for a save of the open chat. A Delete right after it must
        /// not take that save for a change to the chat.
        func testANewChatCanBeDeletedRightAfterItOpens() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                _ = try await loadSavedChat(fixture)
                let newTabID = await fixture.viewModel.createAndActivateSessionTab()
                let tabID = try XCTUnwrap(newTabID)
                fixture.viewModel.storeEditorDraftText(for: tabID, "Not sent yet")

                let report = await fixture.prompt.closeComposeTab(tabID)

                XCTAssertEqual(report.rejections.map(\.message), [], "Delete must wait for the queued save")
                XCTAssertEqual(report.removedComposeTabIDs, [tabID])
            }
        }

        func testDeletingTwoLinksKeepsTheOtherCopy() async throws {
            try await withSavedTabFixture(selectsTab: true, savedUnderPreviousName: true) { fixture in
                let primary = try registerOriginalFolder(fixture, copying: fixture.savedFileBytes)
                let held = try await loadSavedChat(fixture)
                XCTAssertEqual(held.session.persistedSourceFileURL, fixture.savedFileURL)
                let manager = fixture.window.workspaceManager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                let copy = StashedTab(tab: ComposeTabState(name: "Archived copy", activeAgentSessionID: fixture.sessionID))
                manager.workspaces[index].stashedTabs = [copy]
                fixture.prompt.loadComposeTabsFromWorkspace(manager.workspaces[index])

                let report = await fixture.prompt.deleteComposeAndStashedTabs(
                    composeTabIDs: [], archivedTargets: [.init(stashedTabID: copy.id, tabID: copy.tab.id)]
                )

                XCTAssertEqual(report.removedComposeTabIDs, [fixture.tabID])
                XCTAssertEqual(report.removedStashedTabIDs, [copy.id])
                XCTAssertTrue(report.cleanupIssues.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                XCTAssertEqual(try? Data(contentsOf: primary), fixture.savedFileBytes, "Keep the other folder's copy")
            }
        }

        /// Merging two copies of a workspace can leave two archived tabs with one ID and different chats.
        func testTwoArchivedChatsThatShareATabAreListedAndDeletedOneAtATime() async throws {
            // A chat's file can still name the tab that the chat had before.
            for fileNamesTab in [true, false] {
                try await withSavedTabFixture(linksTab: false) { fixture in
                    let manager = fixture.window.workspaceManager
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    let shared = UUID()
                    var files: [String: URL] = [:]
                    var stashes: [StashedTab] = []
                    for (name, tabID) in [("First", shared), ("Second", shared), ("Unrelated", UUID())] {
                        let row = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: name)
                        let savedTabID = name == "First" && !fileNamesTab ? UUID() : tabID
                        let chat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: savedTabID, name: name).withItems([row])
                        files[name] = try await AgentSessionDataService.shared.saveAgentSession(chat, for: fixture.workspace)
                        stashes.append(StashedTab(tab: ComposeTabState(id: tabID, name: name, activeAgentSessionID: chat.id)))
                    }
                    manager.workspaces[index].stashedTabs = stashes

                    try await withWindowAfterIndexRebuild(fixture) { second in
                        let model = second.agentModeViewModel
                        @MainActor func listed(_ search: String? = nil) -> [String] {
                            model.filteredArchivedSessionTabs(second.workspaceManager.activeWorkspace?.stashedTabs ?? [], searchText: search).map(\.tab.name)
                        }
                        @MainActor func savedFiles() -> Set<String> {
                            Set(files.filter { FileManager.default.fileExists(atPath: $0.value.path) }.keys)
                        }
                        XCTAssertEqual(listed(), ["First", "Second", "Unrelated"], "List both chats of the tab (file names it: \(fileNamesTab))")
                        XCTAssertEqual(listed("First"), ["First"], "Find a chat by its own name (file names the tab: \(fileNamesTab))")

                        try await clearArchive(in: second)
                        XCTAssertEqual(savedFiles(), ["First", "Second", "Unrelated"], "Clear must keep both chats")
                        XCTAssertEqual(
                            model.ui.sessionSidebar.selectionState.notice?.message,
                            "“First” and “Second” share a tab, so they can’t be deleted together. Delete them one at a time.",
                            "Name both chats"
                        )

                        let report = await second.promptManager.deleteComposeAndStashedTabs(
                            composeTabIDs: [], archivedTargets: [.init(stashedTabID: stashes[1].id, tabID: shared)]
                        )
                        XCTAssertTrue(report.rejections.isEmpty && report.cleanupIssues.isEmpty, "\(report)")
                        XCTAssertEqual(listed(), ["First", "Unrelated"], "The other chat must stay listed (file names the tab: \(fileNamesTab))")
                        XCTAssertEqual(savedFiles(), ["First", "Unrelated"])
                    }
                }
            }
        }

        /// Merging two copies of a workspace can leave another archived tab with the listed chat's tab ID. That tab has no
        /// row if its chat is empty, if the chat's file is gone, or if it has no link.
        func testClearDeletesAListedChatWhoseTabAlsoHasAChatWithoutARow() async throws {
            enum Other: String, CaseIterable {
                case emptyChat = "other chat is empty"
                case missingFile = "other chat's file is gone"
                case unlinkedFirst = "unlinked tab first"
                case unlinkedLast = "unlinked tab last"
            }
            for other in Other.allCases {
                let label = "(\(other.rawValue))"
                try await withSavedTabFixture(linksTab: false) { fixture in
                    let manager = fixture.window.workspaceManager
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    let shared = UUID()
                    let row = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Listed")
                    let chat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: shared, name: "Listed").withItems([row])
                    let listedFile = try await AgentSessionDataService.shared.saveAgentSession(chat, for: fixture.workspace)
                    let listed = StashedTab(tab: ComposeTabState(id: shared, name: "Listed", activeAgentSessionID: chat.id))
                    var otherTab = StashedTab(tab: ComposeTabState(id: shared, name: "Other"))
                    var otherFile: URL?
                    if other == .emptyChat || other == .missingFile {
                        let otherChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: shared, name: "Other")
                            .withItems(other == .missingFile ? [row] : [])
                        let file = try await AgentSessionDataService.shared.saveAgentSession(otherChat, for: fixture.workspace)
                        if other == .missingFile {
                            try FileManager.default.removeItem(at: file)
                        }
                        otherTab.tab.activeAgentSessionID = otherChat.id
                        otherFile = file
                    }
                    manager.workspaces[index].stashedTabs = other == .unlinkedFirst ? [otherTab, listed] : [listed, otherTab]

                    try await withWindowAfterIndexRebuild(fixture) { second in
                        let model = second.agentModeViewModel
                        @MainActor func archive() -> [StashedTab] {
                            second.workspaceManager.activeWorkspace?.stashedTabs ?? []
                        }
                        XCTAssertEqual(model.filteredArchivedSessionTabs(archive()).map(\.tab.name), ["Listed"], "List the chat once \(label)")
                        XCTAssertEqual(
                            model.filteredArchivedSessionTabs(archive(), searchText: "Listed").map(\.id), [listed.id],
                            "Find the chat by its own name \(label)"
                        )

                        try await clearArchive(in: second)

                        XCTAssertFalse(FileManager.default.fileExists(atPath: listedFile.path), "Clear must delete the listed chat \(label)")
                        XCTAssertNil(model.ui.sessionSidebar.selectionState.notice, "Clear must succeed \(label)")
                        XCTAssertEqual(archive(), [otherTab], "Leave the tab without a row alone \(label)")
                        if let otherFile {
                            XCTAssertEqual(FileManager.default.fileExists(atPath: otherFile.path), other == .emptyChat, "Keep the empty chat's file")
                        }
                    }
                }
            }
        }

        func testMCPCleanupDeletesOneCopyOfEachRequestedChat() async throws {
            try await withSavedTabFixture(selectsTab: true, savedUnderPreviousName: true) { fixture in
                let primary = try registerOriginalFolder(fixture, copying: fixture.savedFileBytes)
                let held = try await loadSavedChat(fixture)
                held.session.isMCPOriginated = true
                let child = AgentSession(
                    workspaceID: fixture.workspace.id, composeTabID: UUID(), name: "Child",
                    parentSessionID: fixture.sessionID, isMCPOriginated: true
                )
                let tab = try ComposeTabState(id: XCTUnwrap(child.composeTabID), name: child.name, activeAgentSessionID: child.id)
                let shown = fixture.savedFileURL.deletingLastPathComponent().appendingPathComponent("AgentSession-\(child.id.uuidString).json")
                let hidden = primary.deletingLastPathComponent().appendingPathComponent(shown.lastPathComponent)
                try JSONEncoder().encode(child).write(to: shown)
                var copy = child
                copy.name = "Earlier"
                let before = try JSONEncoder().encode(copy)
                try before.write(to: hidden)
                let manager = fixture.window.workspaceManager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[index].composeTabs.append(tab)
                let workspace = manager.workspaces[index]
                fixture.prompt.loadComposeTabsFromWorkspace(workspace)
                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
                let entry = AgentSessionRestoreSupport.buildSidebarIndexEntry(from: child, tabID: tab.id, name: child.name)
                fixture.viewModel.test_installSessionIndexSnapshot([child.id: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)

                let reply = try await cleanUpSessions([fixture.sessionID, child.id], using: makeAgentManageService(fixture.window))

                XCTAssertEqual(reply.objectValue?["deleted_count"]?.intValue, 2, "\(reply)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: shown.path))
                XCTAssertEqual(try? Data(contentsOf: primary), fixture.savedFileBytes, "Keep the parent's other copy")
                XCTAssertEqual(try? Data(contentsOf: hidden), before, "Keep the child's other copy")
                for entry in try XCTUnwrap(reply.objectValue?["deleted_sessions"]?.arrayValue).compactMap(\.objectValue) {
                    XCTAssertTrue(entry["message"]?.stringValue?.contains("A copy of this chat") == true, "Say that a copy stays: \(entry)")
                }
            }
        }

        func testMCPCleanupDeletesAnArchivedChat() async throws {
            for copyCheckFails in [false, true] {
                try await withSavedTabFixture(linksTab: false) { fixture in
                    var chat = try JSONDecoder().decode(AgentSession.self, from: fixture.savedFileBytes)
                    chat.isMCPOriginated = true
                    try JSONEncoder().encode(chat).write(to: fixture.savedFileURL)
                    let manager = fixture.window.workspaceManager
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    manager.workspaces[index].stashedTabs = [StashedTab(tab: ComposeTabState(name: "Archived", activeAgentSessionID: chat.id))]
                    fixture.prompt.loadComposeTabsFromWorkspace(manager.workspaces[index])
                    let live = AgentManageMCPToolService.CleanupDependencies.live
                    let service = makeAgentManageService(fixture.window, cleanupDependencies: .init(
                        loadPersistedMetadata: { id, workspace in
                            if copyCheckFails, !FileManager.default.fileExists(atPath: fixture.savedFileURL.path) {
                                throw CocoaError(.fileReadCorruptFile)
                            }
                            return try await live.loadPersistedMetadata(id, workspace)
                        },
                        loadPersistedSession: live.loadPersistedSession,
                        finalizePersistedReferences: live.finalizePersistedReferences,
                        checkCancellation: live.checkCancellation
                    ))

                    let reply = try await cleanUpSessions([chat.id], using: service)

                    XCTAssertEqual(reply.objectValue?["deleted_count"]?.intValue, 1, "Delete the archived chat: \(reply)")
                    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                    let archived = try XCTUnwrap(manager.workspaces[index].stashedTabs.first)
                    XCTAssertNil(archived.tab.activeAgentSessionID, "The archive must not link to a deleted chat")
                    let message = reply.objectValue?["deleted_sessions"]?.arrayValue?.first?.objectValue?["message"]?.stringValue
                    XCTAssertEqual(message?.hasPrefix("Couldn't check for a copy"), copyCheckFails ? true : nil, "Report only a failed check: \(reply)")
                }
            }
        }

        /// Merging two copies of a workspace can also leave an archived tab without a link next to one with the same ID and a chat.
        func testMCPCleanupDeletesAnArchivedChatWhenAnUnlinkedTabSharesItsTabID() async throws {
            for unlinkedFirst in [true, false] {
                let label = "(unlinked tab first \(unlinkedFirst))"
                try await withSavedTabFixture(linksTab: false) { fixture in
                    let manager = fixture.window.workspaceManager
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    let shared = UUID()
                    let row = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Linked")
                    let chat = AgentSession(
                        workspaceID: fixture.workspace.id, composeTabID: shared, name: "Linked", isMCPOriginated: true
                    ).withItems([row])
                    let file = try await AgentSessionDataService.shared.saveAgentSession(chat, for: fixture.workspace)
                    let linked = StashedTab(tab: ComposeTabState(id: shared, name: "Linked", activeAgentSessionID: chat.id))
                    let unlinked = StashedTab(tab: ComposeTabState(id: shared, name: "Blank"))
                    manager.workspaces[index].stashedTabs = unlinkedFirst ? [unlinked, linked] : [linked, unlinked]

                    try await withWindowAfterIndexRebuild(fixture) { second in
                        let model = second.agentModeViewModel
                        @MainActor func archive() -> [StashedTab] {
                            second.workspaceManager.activeWorkspace?.stashedTabs ?? []
                        }
                        XCTAssertEqual(model.filteredArchivedSessionTabs(archive()).map(\.tab.name), ["Linked"], "List the chat once \(label)")
                        XCTAssertEqual(
                            model.filteredArchivedSessionTabs(archive(), searchText: "Linked").map(\.id), [linked.id],
                            "Find the chat by its own name \(label)"
                        )

                        let reply = try await cleanUpSessions([chat.id], using: makeAgentManageService(second))

                        XCTAssertEqual(reply.objectValue?["deleted_count"]?.intValue, 1, "\(reply)")
                        XCTAssertEqual(
                            archive().compactMap(\.tab.activeAgentSessionID), [], "The archive must not link to a deleted chat \(label)"
                        )
                        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Delete the chat's file \(label)")
                    }
                }
            }
        }

        /// A link can open another chat in the tab at any wait of a cleanup.
        func testMCPCleanupLeavesAChatThatOpensInTheTabAlone() async throws {
            enum Moment: CaseIterable { case preparation, fileDeletion, providerCleanup }
            for moment in Moment.allCases {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let held = try await loadSavedChat(fixture)
                    held.session.isMCPOriginated = true
                    let opened = AgentSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Opened")
                    _ = try await AgentSessionDataService.shared.saveAgentSession(opened, for: fixture.workspace)
                    @MainActor func openLink() async {
                        let result = await viewModel.activateRoutedAgentSession(
                            tabID: fixture.tabID, sessionID: opened.id, workspace: fixture.workspace
                        )
                        XCTAssertEqual(result, .ready, "Precondition: the link opened the other chat (\(moment)).")
                        viewModel.setAgentRunActive(fixture.tabID, isActive: true)
                    }
                    switch moment {
                    case .preparation:
                        // The deletion waits for every write, and this one ends after the link has opened.
                        let generation = held.session.saveRequestGeneration
                        _ = AgentSavedChats.shared.write(sessionID: UUID()) {
                            await self.waitForDeletionToStart(of: held.session, after: generation)
                            await openLink()
                        }
                    case .fileDeletion:
                        viewModel.test_setAgentSessionDeleter { id, workspace in
                            await openLink()
                            try await AgentSessionDataService.shared.deleteAgentSession(id: id, for: workspace)
                        }
                    case .providerCleanup:
                        held.session.providerSessionID = "conversation"
                        held.session.provider = ProviderWithSlowCleanup(cleanup: openLink)
                    }

                    let reply = try await cleanUpSessions([fixture.sessionID], using: makeAgentManageService(fixture.window))

                    let session = viewModel.sessions[fixture.tabID]
                    XCTAssertEqual(session?.activeAgentSessionID, opened.id, "Keep the chat that opened in the tab (\(moment))")
                    XCTAssertEqual(session?.isDirty, false, "Ask for no save of the chat that opened (\(moment))")
                    XCTAssertTrue(viewModel.tabsWithActiveAgentRun.contains(fixture.tabID), "Keep the run state of the chat that opened (\(moment))")
                    if moment == .providerCleanup {
                        XCTAssertFalse(session === held.session, "The teardown must not reach the chat that opened")
                    }
                    XCTAssertEqual(fixture.window.workspaceManager.composeTab(with: fixture.tabID)?.activeAgentSessionID, opened.id)
                    XCTAssertEqual(
                        FileManager.default.fileExists(atPath: fixture.savedFileURL.path), moment == .preparation,
                        "Delete only a chat that the tab still shows (\(moment))"
                    )
                    XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "partial", "Say that the tab stays (\(moment)): \(reply)")
                    if moment == .preparation {
                        XCTAssertEqual(
                            reply.objectValue?["skipped_sessions"]?.arrayValue?.first?.objectValue?["message"]?.stringValue,
                            "The tab's chat changed or loaded during the request, so nothing was deleted.", "Tell the agent why"
                        )
                    }
                    viewModel.setAgentRunActive(fixture.tabID, isActive: false)
                }
            }
        }

        private struct ProviderWithSlowCleanup: HeadlessAgentProvider {
            let cleanup: @MainActor () async -> Void

            func streamAgentMessage(_: AgentMessage, runID _: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
                AsyncThrowingStream { $0.finish() }
            }

            func cleanupConversation(
                _: ProviderConversationCleanupHandle, action _: ProviderConversationCleanupAction
            ) async -> ProviderConversationCleanupOutcome {
                await cleanup()
                return .unsupported(message: "")
            }

            func dispose() async {}
        }

        /// The cleanup reads a chat's file first, also for a tab that hasn't loaded its chat. If that file goes away,
        /// the copy in the other folder isn't the one it read.
        func testMCPCleanupKeepsTheCopyThatReplacesTheFileItRead() async throws {
            for hasUnloadedTab in [false, true] {
                try await withSavedTabFixture(savedUnderPreviousName: true, linksTab: hasUnloadedTab) { fixture in
                    var chat = try JSONDecoder().decode(AgentSession.self, from: fixture.savedFileBytes)
                    chat.isMCPOriginated = true
                    let bytes = try JSONEncoder().encode(chat)
                    try bytes.write(to: fixture.savedFileURL)
                    let primary = try registerOriginalFolder(fixture, copying: bytes)
                    if hasUnloadedTab {
                        let session = fixture.viewModel.session(for: fixture.tabID)
                        XCTAssertEqual(session.activeAgentSessionID, chat.id, "Precondition: the tab has the chat.")
                        XCTAssertFalse(session.hasLoadedPersistedState, "Precondition: the tab hasn't loaded it.")
                    }
                    let live = AgentManageMCPToolService.CleanupDependencies.live
                    let service = makeAgentManageService(fixture.window, cleanupDependencies: .init(
                        loadPersistedMetadata: { id, workspace in
                            let read = try await live.loadPersistedMetadata(id, workspace)
                            XCTAssertEqual(read?.source, fixture.savedFileURL)
                            try FileManager.default.removeItem(at: fixture.savedFileURL)
                            return read
                        },
                        loadPersistedSession: { id, workspace in
                            let read = try await live.loadPersistedSession(id, workspace)
                            if hasUnloadedTab {
                                XCTAssertEqual(read?.fileURL, fixture.savedFileURL)
                                try FileManager.default.removeItem(at: fixture.savedFileURL)
                            }
                            return read
                        },
                        finalizePersistedReferences: live.finalizePersistedReferences,
                        checkCancellation: live.checkCancellation
                    ))

                    let reply = try await cleanUpSessions([chat.id], using: service)

                    XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "partial")
                    XCTAssertEqual(try? Data(contentsOf: primary), bytes, "Keep the copy it didn't read (unloaded tab \(hasUnloadedTab))")
                }
            }
        }

        func testMCPCleanupReportsARefusedCloseAfterFileDeletion() async throws {
            for hasCopy in [false, true] {
                try await withSavedTabFixture(selectsTab: true, savedUnderPreviousName: hasCopy) { fixture in
                    if hasCopy {
                        _ = try registerOriginalFolder(fixture, copying: fixture.savedFileBytes)
                    }
                    let held = try await loadSavedChat(fixture)
                    held.session.isMCPOriginated = true
                    let token = fixture.prompt.setComposeTabsRemovalPreflight { _, _, _ in
                        .abort(.init(stage: .requiredSessionFlush, tabID: fixture.tabID, message: "Save failed"))
                    }
                    defer { fixture.prompt.removeComposeTabsRemovalPreflight(token) }

                    let reply = try await cleanUpSessions([fixture.sessionID], using: makeAgentManageService(fixture.window))

                    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                    XCTAssertNotNil(fixture.window.workspaceManager.composeTab(with: fixture.tabID))
                    XCTAssertEqual(reply.objectValue?["status"]?.stringValue, "partial", "Report the incomplete close")
                    let result = try XCTUnwrap(reply.objectValue?["deleted_sessions"]?.arrayValue?.first?.objectValue)
                    XCTAssertEqual(result["local_cleanup_completed"]?.boolValue, false)
                    let copy = "\nA copy of this chat in another folder of the workspace stays, so list_sessions still shows it."
                    XCTAssertEqual(
                        result["message"]?.stringValue, "The chat file was deleted. Save failed" + (hasCopy ? copy : ""),
                        "Report the open tab and any copy (copy \(hasCopy))"
                    )
                }
            }
        }

        /// The refusal must come before the deletion cancels the queued save, or the edit of the chat in the tab is lost.
        func testDeleteSessionRefusesAChatTheTabDoesNotShow() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let held = try await loadSavedChat(fixture)
                // A rename would also save the workspace, which saves the open chat at once.
                let message = AgentChatItem.user("Added before the refusal", sequenceIndex: held.session.nextSequenceIndex)
                held.session.appendItem(message)
                let queuedSave = try XCTUnwrap(held.session.saveDebounceTask, "Precondition: the message queued a save.")
                let generation = held.session.saveRequestGeneration

                do {
                    try await viewModel.deleteSession(
                        tabID: fixture.tabID, sessionID: UUID(), workspace: fixture.workspace, deletion: .init()
                    )
                    XCTFail("Refuse a chat that the tab doesn't show")
                } catch {
                    XCTAssertEqual(error as? AgentModeViewModel.AgentSessionPersistenceFailure, .init(
                        operation: .delete, tabID: fixture.tabID,
                        message: "The tab's chat changed or loaded during the request, so nothing was deleted."
                    ))
                }

                XCTAssertFalse(queuedSave.isCancelled, "Keep the queued save")
                XCTAssertEqual(held.session.saveRequestGeneration, generation, "Leave the queued save alone")
                XCTAssertTrue(viewModel.sessions[fixture.tabID] === held.session, "Keep the chat's session")
                XCTAssertEqual(
                    fixture.window.workspaceManager.composeTab(with: fixture.tabID)?.activeAgentSessionID, fixture.sessionID, "Keep the tab"
                )
                await queuedSave.value
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: fixture.workspace)
                XCTAssertEqual(try userMessages(in: XCTUnwrap(saved)), [fixture.savedRowID, message.id], "Save the message")
            }
        }

        func testMCPCleanupChecksTheChatAfterPendingWrites() async throws {
            enum Change: CaseIterable { case runStarts, requestCancelled }
            for change in Change.allCases {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let held = try await loadSavedChat(fixture)
                    held.session.isMCPOriginated = true
                    let generation = held.session.saveRequestGeneration
                    let request = Task {
                        try await cleanUpSessions([fixture.sessionID], using: makeAgentManageService(fixture.window))
                    }
                    let write = AgentSavedChats.shared.write(sessionID: fixture.sessionID) {
                        await self.waitForDeletionToStart(of: held.session, after: generation)
                        switch change {
                        case .runStarts: held.session.runState = .running
                        case .requestCancelled: request.cancel()
                        }
                    }
                    defer { held.session.runState = .idle }

                    let reply = try await request.value
                    try await write.value

                    XCTAssertEqual(
                        reply.objectValue?["skipped_sessions"]?.arrayValue?.first?.objectValue?["reason"]?.stringValue,
                        change == .runStarts ? "skipped_active" : "mutation_cancelled"
                    )
                    XCTAssertEqual(try? Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes, "Keep the chat after a change (\(change))")
                    if change == .requestCancelled {
                        XCTAssertFalse(held.session.isDirty, "Ask for no save of an unchanged chat")
                    }
                }
            }
        }

        /// A deletion cancels the chat's queued save first, and then waits for every write.
        private func waitForDeletionToStart(of session: AgentModeViewModel.TabSession, after generation: UInt64) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while session.saveRequestGeneration == generation, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertNotEqual(session.saveRequestGeneration, generation, "Precondition: the deletion started.")
        }

        func testSidebarDeleteKeepsACopyThatThisWindowHasNotRead() async throws {
            try await withSavedTabFixture(selectsTab: true, savedUnderPreviousName: true) { fixture in
                let primary = try registerOriginalFolder(fixture, copying: fixture.savedFileBytes)
                let held = try await loadSavedChat(fixture)
                XCTAssertEqual(held.session.persistedSourceFileURL, fixture.savedFileURL)
                try await AgentSessionDataService.shared.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: fixture.workspace.id, activationEpoch: 1)
                let entry = try AgentSessionRestoreSupport.buildSidebarIndexEntry(
                    from: JSONDecoder().decode(AgentSession.self, from: fixture.savedFileBytes), tabID: fixture.tabID, name: "Original"
                )
                fixture.viewModel.test_installSessionIndexSnapshot(
                    [fixture.sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: fixture.workspace
                )

                let report = await fixture.prompt.deleteComposeAndStashedTabs(composeTabIDs: [fixture.tabID], archivedTargets: [])

                XCTAssertEqual(report.cleanupIssues.map(\.tabID), [fixture.tabID])
                XCTAssertEqual(report.cleanupIssues.first?.message, "The chat's file was deleted, or another copy has replaced it.", "Say why the file stays")
                XCTAssertEqual(fixture.viewModel.ownerValidatedSessionIndex[fixture.sessionID], entry, "A failed deletion must keep the index entry")
                XCTAssertEqual(try? Data(contentsOf: primary), fixture.savedFileBytes, "Delete must spare the copy this window hasn't read")
            }
        }

        func testAChatWhoseShownCopyIsDeletedOpensTheOtherCopyInAnotherWindow() async throws {
            try await withSavedTabFixture(selectsTab: true, savedUnderPreviousName: true) { fixture in
                let primary = try registerOriginalFolder(fixture, copying: fixture.savedFileBytes)
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "first window loads the sibling")
                XCTAssertEqual(held.session.persistedSourceFileURL, fixture.savedFileURL)

                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let tab = fixture.tabID
                    let session = await model.ensureSessionReady(tabID: tab)
                    XCTAssertEqual(session.persistedSourceFileURL, fixture.savedFileURL)
                    try await AgentSessionDataService.shared.deleteAgentSession(id: fixture.sessionID, for: fixture.workspace)
                    _ = model.test_installPersistentSessionBinding(sessionID: nil, on: session)
                    _ = model.test_installPersistentSessionBinding(sessionID: fixture.sessionID, on: session, isNewSession: false)
                    let reopened = await model.ensureSessionReady(tabID: tab)
                    XCTAssertEqual(reopened.persistedSourceFileURL, primary)
                    XCTAssertEqual(try Data(contentsOf: primary), fixture.savedFileBytes)
                    // Window 1 hasn't got the chat any more, so its new name goes to window 2.
                    fixture.viewModel.renameSession(tabID: tab, to: "Reopened edit")
                    await model.flushSave(for: tab)
                    XCTAssertEqual(try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: primary)).name, "Reopened edit")
                    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                }
            }
        }

        func testFirstSaveKeepsItsSourceAcrossAnEditButNotAcrossARebind() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true) { fixture in
                let model = fixture.viewModel
                let tab = fixture.tabID
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "new chat opens")
                let source = fixture.savedFileURL
                var sources: [URL?] = []
                model.test_setAgentSessionSaver { [weak model] chat, _, _ in
                    sources.append(chat.fileURL)
                    if sources.count == 1 {
                        model?.renameSession(tabID: tab, to: "Second")
                    }
                    return source
                }
                model.renameSession(tabID: tab, to: "First")
                await model.flushSave(for: tab)
                XCTAssertTrue(held.session.isDirty)
                await model.flushSave(for: tab)
                XCTAssertEqual(sources, [nil, source])

                let replacementID = UUID()
                model.test_setAgentSessionSaver { [weak model] _, _, _ in
                    _ = model?.test_installPersistentSessionBinding(sessionID: replacementID, on: held.session)
                    return source
                }
                model.renameSession(tabID: tab, to: "Third")
                await model.flushSave(for: tab)
                XCTAssertEqual(held.session.activeAgentSessionID, replacementID)
                XCTAssertNil(held.session.persistedSourceFileURL)
            }
        }

        func testLateLoadKeepsTheSourceOfTheNewBinding() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                let newID = UUID()
                _ = fixture.viewModel.test_installPersistentSessionBinding(sessionID: newID, on: held.session)
                let replacement = fixture.rootURL.appendingPathComponent("AgentSession-\(newID).json")
                held.session.persistedSourceFileURL = replacement
                fixture.gate.open()
                await held.producer.value
                XCTAssertEqual(held.session.persistedSourceFileURL, replacement)
                XCTAssertTrue(held.session.items.isEmpty)
            }
        }

        func testOpeningAnOlderTranscriptNormalizesTheViewWithoutSaving() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                var legacy = try JSONDecoder().decode(AgentSession.self, from: fixture.savedFileBytes)
                legacy.serializationVersion = 1
                var transcript = try XCTUnwrap(legacy.transcript)
                let turn = try XCTUnwrap(transcript.turns.indices.first)
                transcript.turns[turn].frozenDetailedToolTailLimit = 99
                legacy.transcript = transcript
                let bytes = try JSONEncoder().encode(legacy)
                try bytes.write(to: fixture.savedFileURL)
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "older transcript opens")
                XCTAssertEqual(held.session.items.map(\.id), [fixture.savedRowID])
                XCTAssertNil(held.session.transcript.turns.first?.frozenDetailedToolTailLimit)
                await fixture.viewModel.flushSave(for: fixture.tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), bytes)
            }
        }

        func testFailedLoadKeepsItsFileUntilRetrySucceeds() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true, savedUnderPreviousName: true) { fixture in
                let original = try registerOriginalFolder(fixture, copying: nil)
                XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the first load finishes")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable, "Precondition: the load failed.")

                let draft = "Message for the chat that didn't load"
                viewModel.storeDraftText(for: tabID, draft)
                held.session.pendingInitialStartLocation = .newWorktree
                let sendResult = await viewModel.submitUserTurnCreatingSessionIfNeeded(text: draft)
                XCTAssertEqual(sendResult, .blocked(message: AgentModeViewModel.TabSession.savedChatLoadFailedMessage))
                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), draft, "The refused message stays in the composer.")
                XCTAssertFalse(held.session.items.contains { $0.kind == .user }, "The refused message added no row.")
                XCTAssertEqual(held.session.worktreeBindings, [], "The refused message bound no worktree.")
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes, "After the refused message")

                viewModel.renameSession(tabID: tabID, to: "Renamed after the failed load")
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes, "After a rename")

                viewModel.clearChat(tabID: tabID)
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes, "After Clear Chat")
                XCTAssertTrue(held.session.isDirty, "Precondition: the rename and Clear Chat are still unsaved.")

                try fixture.savedFileBytes.write(to: fixture.savedFileURL)
                viewModel.retryTranscriptRestoration(tabID: tabID)
                await waitForActivations(2, in: fixture, description: "Retry of the repaired file finishes")
                // The first load, the read before the refused send, and Retry.
                assertSavedTranscriptPublished(fixture, held, expectedLoadCount: 3)

                let nameAfterRetry = "Renamed after Retry"
                viewModel.renameSession(tabID: tabID, to: nameAfterRetry)
                await viewModel.flushSave(for: tabID)
                try await assertFileHoldsSavedRow(fixture, named: nameAfterRetry)
            }
        }

        /// Edits made while a saved chat loads mark it changed while the session holds none of the
        /// chat's messages yet. No save may write it until the load ends. The load keeps the edits,
        /// including an Auto Edit switch, and saves them without waiting for another change.
        func testEditsDuringALoadWaitForItAndThenReachTheFile() async throws {
            let autoEditDefaultsKey = "agentModeAutoEditEnabled"
            let previousAutoEditDefault = UserDefaults.standard.object(forKey: autoEditDefaultsKey)
            defer {
                // Switching Auto Edit also sets the default for new chats.
                if let previousAutoEditDefault {
                    UserDefaults.standard.set(previousAutoEditDefault, forKey: autoEditDefaultsKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: autoEditDefaultsKey)
                }
            }
            // A new session starts with the global default. Setting it off matches the saved chat,
            // so switching Auto Edit on below is a change the load must keep.
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(false)
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                // Compares with the bytes before each save, so a write by one edit's save doesn't
                // also fail the next edit's check.
                func assertSaveLeavesFileAlone(after edit: String) async throws {
                    let bytesBefore = try Data(contentsOf: fixture.savedFileURL)
                    await viewModel.flushSave(for: tabID)
                    XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), bytesBefore, "A save after \(edit) during the load")
                }

                try await waitUntil("the session follows Auto Edit") { held.session.applyEditsApprovalSubscriptionID != nil }
                XCTAssertFalse(held.session.autoEditEnabled, "Precondition: the session starts with Auto Edit off.")
                XCTAssertFalse(held.session.isDirty, "Precondition: nothing has changed the chat yet.")
                let autoEdit = true
                viewModel.setAutoEditEnabled(autoEdit)
                XCTAssertTrue(held.session.isDirty, "The switch counts as a change before the approval store reports it.")
                try await waitUntil("the session takes the Auto Edit switch") { held.session.autoEditEnabled == autoEdit }
                try await assertSaveLeavesFileAlone(after: "switching Auto Edit")

                let newName = "Renamed while loading"
                viewModel.renameSession(tabID: tabID, to: newName)
                try await assertSaveLeavesFileAlone(after: "a rename")

                let taggedPath = "Sources/Tagged.swift"
                viewModel.addPendingTaggedFile(tabID: tabID, relativePath: taggedPath)
                try await assertSaveLeavesFileAlone(after: "tagging a file")
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes)

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                assertSavedTranscriptPublished(fixture, held)
                XCTAssertEqual(held.session.pendingTaggedFileAttachments.map(\.relativePath), [taggedPath])
                XCTAssertEqual(held.session.autoEditEnabled, autoEdit, "The load kept the Auto Edit switch.")
                XCTAssertEqual(viewModel.ownerValidatedSessionIndex[fixture.sessionID]?.name, newName, "The sidebar shows the new name.")
                let saveAfterLoad = try XCTUnwrap(held.session.saveDebounceTask)
                XCTAssertFalse(saveAfterLoad.isCancelled, "The load scheduled a save for the edits.")
                await saveAfterLoad.value
                try await assertFileHoldsSavedRow(fixture, named: newName, autoEditEnabled: autoEdit)
            }
        }

        /// A load replaces the chat's provider, model, effort, and model parameters with the saved ones,
        /// so the composer doesn't accept a choice until the chat has loaded. One made after that
        /// reaches the file.
        func testModelParametersAreLockedUntilTheChatHasLoaded() async throws {
            func effort(_ value: String) -> ACPModelParameterSelection {
                ACPModelParameterSelection(
                    providerID: .cursor,
                    baseModelRaw: "grok-4.6",
                    kind: .thinking,
                    configID: "effort",
                    valueRaw: value
                )
            }
            restoreRememberedPicksAfterTest()
            AgentACPModelRegistry.shared.test_reset(providerID: .cursor)
            defer { AgentACPModelRegistry.shared.test_reset(providerID: .cursor) }
            try await withSavedTabFixture(selectsTab: true, savedCursorEffort: effort("medium")) { fixture in
                let viewModel = fixture.viewModel
                viewModel.test_agentAvailabilityContextOverride = .init(cursorAvailable: true)
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                XCTAssertEqual(held.session.selectedAgent, .claudeCode, "Precondition: a chat without model parameters.")
                XCTAssertTrue(viewModel.makeComposerProps(tabID: fixture.tabID).areModelControlsDisabled)
                // The sidebar's saved entry gives an unloaded chat its agent, model, and parameters.
                held.session.selectedAgent = .cursor
                held.session.selectedModelRaw = "grok-4.6"
                held.session.acpModelParameterSelections = [effort("medium")]
                viewModel.applySessionToBindings(held.session)
                XCTAssertEqual(viewModel.selectedAgent, .cursor, "Precondition: the composer shows the chat's agent.")

                XCTAssertTrue(viewModel.makeComposerProps(tabID: fixture.tabID).areModelControlsDisabled)
                viewModel.selectACPModelParameter(effort("high"))
                await viewModel.clearSavedACPModelParameter(providerID: .cursor, baseModelRaw: "grok-4.6", kind: .thinking)
                XCTAssertEqual(held.session.acpModelParameterSelections, [effort("medium")], "The chat isn't loaded yet.")
                let picks: [(label: String, pick: () -> Void)] = [
                    ("a provider", { viewModel.selectAgentAndModel(agent: .claudeCode, rawModel: "claude-opus-5-5") }),
                    ("a model", { viewModel.selectModel(rawModel: "composer-2.5") }),
                    ("an effort", { viewModel.selectReasoningEffort(.high) })
                ]
                for (label, pick) in picks {
                    pick()
                    XCTAssertEqual([held.session.selectedAgent, viewModel.selectedAgent], [.cursor, .cursor], label)
                    XCTAssertEqual([held.session.selectedModelRaw, viewModel.selectedModelRaw], ["grok-4.6", "grok-4.6"], label)
                    XCTAssertEqual([held.session.selectedReasoningEffortRaw, viewModel.selectedReasoningEffortRaw], [nil, nil], label)
                }

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                XCTAssertFalse(held.session.needsSave, "Opening the chat changes nothing in it.")
                XCTAssertEqual(held.session.acpModelParameterSelections, [effort("medium")], "The load applied the saved value.")
                XCTAssertFalse(viewModel.ui.composer.props.areModelControlsDisabled)
                viewModel.selectACPModelParameter(effort("high"))
                XCTAssertEqual(held.session.acpModelParameterSelections, [effort("high")])
                await viewModel.flushSave(for: fixture.tabID)
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: fixture.workspace)
                XCTAssertEqual(saved?.acpModelParameterSelections, [effort("high")])
            }
        }

        /// A pick changes nothing else in the chat, so no other change gets it into the file. That goes
        /// for a pick in the composer and for one by an agent through `agent_manage`.
        func testAPickedProviderModelOrEffortReachesTheChatsFile() async throws {
            struct Selection: Equatable {
                var agent: AgentProviderKind
                var model: String
                var effort: String?
            }
            typealias Pick = (_ viewModel: AgentModeViewModel, _ tabID: UUID) async throws -> Void
            let cases: [(label: String, saved: Selection?, pick: Pick, picked: Selection)] = [
                (
                    "a provider with the same model",
                    .init(agent: .claudeCode, model: "default"),
                    { viewModel, _ in viewModel.selectAgentAndModel(agent: .openCode, rawModel: "default") },
                    .init(agent: .openCode, model: "default")
                ),
                (
                    "a model",
                    .init(agent: .claudeCode, model: "claude-opus-5-5"),
                    { viewModel, _ in viewModel.selectAgentAndModel(agent: .claudeCode, rawModel: "claude-opus-4-6") },
                    .init(agent: .claudeCode, model: "claude-opus-4-6:high")
                ),
                (
                    "a model that left the list while the menu was open",
                    .init(agent: .cursor, model: "grok-4.6"),
                    { viewModel, _ in viewModel.selectAgentAndModel(agent: .cursor, rawModel: "no-longer-listed") },
                    .init(agent: .cursor, model: "no-longer-listed")
                ),
                (
                    "a Codex effort",
                    .init(agent: .codexExec, model: "gpt-5.4", effort: "medium"),
                    { viewModel, _ in viewModel.selectReasoningEffort(.high) },
                    .init(agent: .codexExec, model: "gpt-5.4", effort: "high")
                ),
                (
                    "a model by an agent",
                    .init(agent: .claudeCode, model: "claude-opus-5-5"),
                    { viewModel, tabID in
                        try await viewModel.mcpConfigureSession(
                            tabID: tabID, agentRaw: "claudeCode", modelRaw: "claude-opus-4-6", reasoningEffortRaw: nil
                        )
                    },
                    .init(agent: .claudeCode, model: "claude-opus-4-6:high")
                ),
                (
                    "an effort by an agent",
                    .init(agent: .codexExec, model: "gpt-5.4", effort: "medium"),
                    { viewModel, tabID in
                        try await viewModel.mcpConfigureSession(tabID: tabID, agentRaw: nil, modelRaw: nil, reasoningEffortRaw: "high")
                    },
                    .init(agent: .codexExec, model: "gpt-5.4", effort: "high")
                ),
                (
                    "the model that a new chat has already, by an agent",
                    nil,
                    { viewModel, tabID in
                        try await viewModel.mcpConfigureSession(
                            tabID: tabID, agentRaw: "claudeCode", modelRaw: "default", reasoningEffortRaw: nil
                        )
                    },
                    .init(agent: .claudeCode, model: "default")
                ),
                // Last, because a model without a pick of its own starts at the last effort of any Claude model.
                (
                    "a Claude effort, for a model ID that names another one",
                    .init(agent: .claudeCode, model: "claude-sonnet-5-6:high"),
                    { viewModel, _ in viewModel.setClaudeEffortLevel(.low) },
                    .init(agent: .claudeCode, model: "claude-sonnet-5-6:low")
                )
            ]
            try await withLightViewModel { viewModel, workspace in
                @MainActor func savedSelection(_ sessionID: UUID) async throws -> Selection? {
                    let chat = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                    return try chat.map {
                        try Selection(
                            agent: XCTUnwrap($0.agentKind.flatMap(AgentProviderKind.init(rawValue:))),
                            model: XCTUnwrap($0.agentModel),
                            effort: $0.agentReasoningEffort
                        )
                    }
                }
                var picked: [(label: String, session: AgentModeViewModel.TabSession, selection: Selection)] = []
                for testCase in cases {
                    let shown = testCase.saved ?? testCase.picked
                    let session = showChat(in: viewModel, agent: shown.agent, model: shown.model, effort: shown.effort)
                    let sessionID = try XCTUnwrap(session.activeAgentSessionID)
                    if testCase.saved != nil {
                        session.isDirty = true
                        await viewModel.flushSave(for: session.tabID)
                    }
                    let before = try await savedSelection(sessionID)
                    XCTAssertEqual(before, testCase.saved, "Precondition: \(testCase.label)")
                    XCTAssertFalse(session.needsSave, "Precondition: \(testCase.label)")

                    try await testCase.pick(viewModel, session.tabID)
                    picked.append((testCase.label, session, testCase.picked))
                }
                // Read only now, because the Claude effort schedules the saves of all Claude chats again.
                for (label, session, selection) in picked {
                    try await XCTUnwrap(session.saveDebounceTask, label).value
                    let saved = try await savedSelection(XCTUnwrap(session.activeAgentSessionID))
                    XCTAssertEqual(saved, selection, label)
                }
            }
        }

        /// An agent resumes a Codex chat with an effort that is never remembered for a model, and once more
        /// with only its ID before the first call is saved. The second call names no selection, so it
        /// changes none.
        func testASecondResumeWithoutASelectionKeepsTheCodexEffort() async throws {
            let discovery = CodexDiscoveryTestState.capture()
            defer { discovery.restore() }
            let model = "gpt-6.3-astra"
            CodexDiscoveryTestState.setDiscoveredModels([
                CodexDiscoveryTestState.remoteModel(model, efforts: ["low", "high", "persistent"], defaultEffort: "low", isDefault: true)
            ])
            try await withLightViewModel { viewModel, workspace in
                let session = showChat(in: viewModel, agent: .codexExec, model: model, effort: "persistent")
                viewModel.test_codexCoordinator.recordLastUsedReasoningEffort(.high, forModelRaw: model)
                session.isDirty = true
                await viewModel.flushSave(for: session.tabID)

                try await viewModel.mcpConfigureSession(
                    tabID: session.tabID, agentRaw: "codexExec", modelRaw: "\(model)-persistent", reasoningEffortRaw: "persistent"
                )
                XCTAssertTrue(session.needsSave, "Precondition: the first call isn't saved yet.")
                try await viewModel.mcpConfigureSession(tabID: session.tabID, agentRaw: nil, modelRaw: nil, reasoningEffortRaw: nil)

                XCTAssertEqual(session.selectedReasoningEffortRaw, "persistent")
                await viewModel.flushSave(for: session.tabID)
                let saved = try await AgentSessionDataService.shared.loadAgentSession(
                    id: XCTUnwrap(session.activeAgentSessionID), for: workspace
                )
                XCTAssertEqual(saved?.agentModel, model)
                XCTAssertEqual(saved?.agentReasoningEffort, "persistent")
            }
        }

        /// Resuming a chat through `agent_manage` saves the model it names, and doesn't change who created
        /// the chat.
        func testResumeSavesItsModelAndKeepsWhoCreatedTheChat() async throws {
            restoreRememberedPicksAfterTest()
            for createdByAgent in [false, true] {
                let label = "created by an agent: \(createdByAgent)"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    var chat = try savedChat(fixture)
                    chat.isMCPOriginated = createdByAgent
                    chat.agentKind = AgentProviderKind.claudeCode.rawValue
                    chat.agentModel = "claude-opus-5-5"
                    try JSONEncoder().encode(chat).write(to: fixture.savedFileURL)
                    fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                    _ = try await loadSavedChat(fixture)
                    ClaudeAgentToolPreferences.setEffortLevel(.medium, forModelRaw: "claude-opus-4-6", agentKind: .claudeCode)
                    indexSavedChat(fixture.sessionID, tabID: fixture.tabID, name: "Saved session", in: viewModel)

                    _ = try await makeAgentManageService(fixture.window).execute(args: [
                        "op": .string("resume_session"),
                        "session_id": .string(fixture.sessionID.uuidString),
                        "model_id": .string("claudeCode:claude-opus-4-6")
                    ])
                    await viewModel.flushSave(for: fixture.tabID)
                    await viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)

                    let saved = try savedChat(fixture)
                    XCTAssertEqual(saved.agentModel, "claude-opus-4-6:medium", label)
                    XCTAssertEqual(saved.isMCPOriginated, createdByAgent, label)
                }
            }
        }

        /// A Claude effort belongs to the chat it was picked in. Another chat on the same model keeps its
        /// own, also while both run.
        func testAClaudeEffortPickLeavesOtherChatsAlone() async throws {
            try await withLightViewModel { viewModel, workspace in
                let recorder = StartupTestClaudeRecorder()
                let chats = (0 ..< 2).map { _ in
                    showChat(in: viewModel, agent: .claudeCode, model: "claude-sonnet-5-6:high", effort: nil)
                }
                for chat in chats {
                    chat.claudeController = recorder.makeRuntime(runID: UUID())
                    chat.runState = .running
                }

                // The second pick gives a wrong setting for the first chat time to arrive.
                for (count, effort) in [ClaudeCodeEffortLevel.medium, .low].enumerated() {
                    viewModel.setClaudeEffortLevel(effort)
                    try await waitUntil("the second chat's process gets the effort") {
                        recorder.appliedModels.count { $0.runtime == 1 } > count
                    }
                }

                XCTAssertEqual(chats.map(\.selectedModelRaw), ["claude-sonnet-5-6:high", "claude-sonnet-5-6:low"])
                XCTAssertFalse(chats[0].needsSave)
                XCTAssertEqual(recorder.appliedModels, [
                    .init(runtime: 1, model: "claude-sonnet-5-6:medium"),
                    .init(runtime: 1, model: "claude-sonnet-5-6:low")
                ])

                await viewModel.flushSave(for: chats[1].tabID)
                let saved = try await AgentSessionDataService.shared.loadAgentSession(
                    id: XCTUnwrap(chats[1].activeAgentSessionID), for: workspace
                )
                XCTAssertEqual(saved?.agentModel, "claude-sonnet-5-6:low")
                for (chat, effort) in zip(chats, [ClaudeCodeEffortLevel.high, .low]) {
                    viewModel.test_setCurrentTabIDOverride(chat.tabID)
                    viewModel.applySessionToBindings(chat)
                    XCTAssertEqual(viewModel.makeComposerProps().providerControls?.claudeTools?.effortLevel, effort, "The menu's label")
                    chat.runState = .completed
                    chat.claudeController = nil
                }
            }
        }

        /// The last effort picked for a model is only a start value: for a new chat, and for a model that
        /// is new to a chat. The model a chat has already keeps its effort.
        func testNewChatsAndNewModelsStartAtTheLastClaudeEffort() async throws {
            let sonnet = "claude-sonnet-5-6"
            let opus = "claude-opus-5-5"
            try await withLightViewModel { viewModel, _ in
                let shown = showChat(in: viewModel, agent: .claudeCode, model: "\(sonnet):high", effort: nil)
                for (model, effort) in [(sonnet, ClaudeCodeEffortLevel.low), (opus, .medium)] {
                    viewModel.providerBindingService.setClaudeEffortLevel(effort, forModelRaw: model, agentKind: .claudeCode)
                }
                func configure(_ session: AgentModeViewModel.TabSession, _ model: String) async throws {
                    try await viewModel.mcpConfigureSession(
                        tabID: session.tabID, agentRaw: "claudeCode", modelRaw: model, reasoningEffortRaw: nil
                    )
                }

                viewModel.selectAgentAndModel(agent: .claudeCode, rawModel: sonnet)
                XCTAssertEqual(shown.selectedModelRaw, "\(sonnet):high", "The same model again, in the menu")
                XCTAssertFalse(shown.needsSave)
                try await configure(shown, sonnet)
                XCTAssertEqual(shown.selectedModelRaw, "\(sonnet):high", "The same model again, by an agent")

                let newChat = viewModel.session(for: UUID())
                XCTAssertEqual(newChat.selectedModelRaw, "\(sonnet):low", "A new chat")
                try await configure(newChat, opus)
                XCTAssertEqual(newChat.selectedModelRaw, "\(opus):medium", "Another model, by an agent")
                viewModel.selectAgentAndModel(agent: .claudeCode, rawModel: opus)
                XCTAssertEqual(shown.selectedModelRaw, "\(opus):medium", "Another model, in the menu")
            }
        }

        /// An agent can still choose Claude's own default model. An effort picked for it stays in that chat,
        /// also when the agent names the model again.
        func testAnEffortForClaudesOwnDefaultStaysInItsChat() async throws {
            try await withLightViewModel { viewModel, _ in
                let chat = showChat(in: viewModel, agent: .claudeCode, model: "default", effort: nil)
                viewModel.setClaudeEffortLevel(.high)
                viewModel.setClaudeEffortLevel(.low)
                XCTAssertEqual(chat.selectedModelRaw, "default:low")

                try await viewModel.mcpConfigureSession(
                    tabID: chat.tabID, agentRaw: "claudeCode", modelRaw: "default", reasoningEffortRaw: nil
                )
                XCTAssertEqual(chat.selectedModelRaw, "default:low")
                XCTAssertEqual(viewModel.session(for: UUID()).selectedModelRaw, "default", "A new chat")
            }
        }

        /// A chat saved before chats had a Claude effort of their own takes the last one picked for its
        /// model when it loads. Opening it doesn't save it. A click on the effort that is shown makes it the
        /// chat's own, also in the file. A file without any model gets the default one the same way.
        func testAChatSavedWithoutAClaudeEffortTakesTheLastPick() async throws {
            restoreRememberedPicksAfterTest()
            for (savedModel, model, effort, otherEffort) in [
                ("claude-sonnet-5-6", "claude-sonnet-5-6", ClaudeCodeEffortLevel.low, ClaudeCodeEffortLevel.high),
                (nil, "opus", .high, .low)
            ] as [(String?, String, ClaudeCodeEffortLevel, ClaudeCodeEffortLevel)] {
                func pickElsewhere(_ effort: ClaudeCodeEffortLevel) {
                    ClaudeAgentToolPreferences.setEffortLevel(effort, forModelRaw: model, agentKind: .claudeCode)
                }
                let shown = "\(model):\(effort.rawValue)"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    var saved = try savedChat(fixture)
                    saved.agentKind = AgentProviderKind.claudeCode.rawValue
                    saved.agentModel = savedModel
                    try JSONEncoder().encode(saved).write(to: fixture.savedFileURL)
                    pickElsewhere(effort)
                    fixture.viewModel.test_agentAvailabilityContextOverride = .init()

                    let session = try await loadSavedChat(fixture).session

                    XCTAssertEqual(session.selectedModelRaw, shown)
                    XCTAssertFalse(session.needsSave, shown)
                    XCTAssertEqual(try savedChat(fixture).agentModel, savedModel)
                    pickElsewhere(otherEffort)
                    XCTAssertEqual(session.selectedModelRaw, shown)

                    fixture.viewModel.setClaudeEffortLevel(effort)
                    pickElsewhere(otherEffort)
                    await fixture.viewModel.flushSave(for: fixture.tabID)
                    XCTAssertEqual(try savedChat(fixture).agentModel, shown)
                    fixture.viewModel.setClaudeEffortLevel(effort)
                    XCTAssertFalse(session.needsSave, "\(shown): the file has the effort by now")
                }
            }
        }

        /// A chat with messages keeps its provider. A menu that was open before the first message can
        /// still offer another one, and the chat must not get that provider's model either.
        func testALockedChatTakesNoModelOfAnotherProvider() async throws {
            try await withLightViewModel { viewModel, _ in
                let session = showChat(in: viewModel, agent: .codexExec, model: "gpt-5.4", effort: "medium")
                session.hasSentFirstMessage = true

                viewModel.selectAgentAndModel(agent: .claudeCode, rawModel: "claude-opus-5-5")

                XCTAssertEqual([session.selectedAgent, viewModel.selectedAgent], [.codexExec, .codexExec])
                XCTAssertEqual([session.selectedModelRaw, viewModel.selectedModelRaw], ["gpt-5.4", "gpt-5.4"])
                XCTAssertEqual([session.selectedReasoningEffortRaw, viewModel.selectedReasoningEffortRaw], ["medium", "medium"])
                XCTAssertFalse(session.needsSave)
            }
        }

        /// After a workspace switch selects the tab and before Agent Mode activates it, an edit creates
        /// the tab's session while no load runs. No save may write the saved chat then.
        func testEditsBeforeALoadStartsLeaveTheSavedChatAlone() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                XCTAssertNil(viewModel.sessions[tabID], "Precondition: the tab has no session yet.")
                @MainActor
                func assertSaveLeavesFileAlone(after edit: String) async throws {
                    await viewModel.flushSave(for: tabID)
                    XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes, "A save after \(edit)")
                    XCTAssertTrue(viewModel.sessions[tabID]?.isDirty == true, "The refused save left \(edit) unsaved.")
                    XCTAssertNil(viewModel.sessions[tabID]?.persistedLoadTask, "No load started after \(edit).")
                    XCTAssertEqual(fixture.gate.entryCount, 0, "No load started after \(edit).")
                }

                let taggedPath = "Sources/Tagged.swift"
                viewModel.addPendingTaggedFile(tabID: tabID, relativePath: taggedPath)
                let session = try XCTUnwrap(viewModel.sessions[tabID], "The edit created the tab's session.")
                XCTAssertEqual(session.activeAgentSessionID, fixture.sessionID)
                XCTAssertFalse(session.hasLoadedPersistedState, "Precondition: the session holds none of the saved chat.")
                XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), [taggedPath])
                try await assertSaveLeavesFileAlone(after: "tagging a file")

                viewModel.attachImages(tabID: tabID, urls: [fixture.rootURL.appendingPathComponent("missing.png")])
                XCTAssertEqual(session.items.map(\.kind), [.error], "Precondition: the attach added its error row.")
                try await assertSaveLeavesFileAlone(after: "a failed image attach")
            }
        }

        /// A chat with no saved file counts as loaded once its load finds nothing. A rename made
        /// while that load ran was refused a save, so the end of the load saves it.
        func testNewChatSavesAnEditMadeWhileItsLoadRan() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                let name = "Named while loading"
                viewModel.renameSession(tabID: fixture.tabID, to: name)
                await viewModel.flushSave(for: fixture.tabID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path), "Precondition: the save waited for the load.")

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .welcome)
                let saveAfterLoad = try XCTUnwrap(held.session.saveDebounceTask)
                XCTAssertFalse(saveAfterLoad.isCancelled, "The load scheduled a save for the edit.")
                await saveAfterLoad.value
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: fixture.workspace)
                XCTAssertEqual(saved?.name, name)
            }
        }

        /// The sidebar index can name a saved chat for a tab that has no link. That's a guess, so a
        /// rename renames the chat's file without linking the tab to a session that holds none of
        /// the chat. A link installed for a saved chat leaves the session unloaded, while a session
        /// whose ID was just created keeps saving after its first save.
        func testRenameOfAnUnlinkedTabDoesNotLinkTheChatTheIndexGuesses() async throws {
            try await withSavedTabFixture(selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                indexSavedChat(fixture.sessionID, tabID: tabID, name: "Saved session", in: viewModel)
                XCTAssertEqual(viewModel.boundSessionID(for: tabID), fixture.sessionID, "Precondition: the sidebar index names the chat.")
                let session = viewModel.session(for: tabID)
                XCTAssertNil(session.activeAgentSessionID, "Precondition: the tab has no link.")

                let renamed = "Renamed from the sidebar"
                viewModel.renameSession(tabID: tabID, to: renamed)
                XCTAssertNil(session.activeAgentSessionID, "The rename linked the tab.")
                try await waitUntil("the chat's file takes the new name") {
                    (try? Data(contentsOf: fixture.savedFileURL)) != fixture.savedFileBytes
                }
                try await assertFileHoldsSavedRow(fixture, named: renamed)

                let renamedBytes = try Data(contentsOf: fixture.savedFileURL)
                _ = viewModel.test_installPersistentSessionBinding(sessionID: fixture.sessionID, on: session, isNewSession: false)
                XCTAssertFalse(session.hasLoadedPersistedState, "A link to a saved chat starts unloaded.")
                viewModel.renameSession(tabID: tabID, to: "Renamed after linking")
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), renamedBytes, "A save after linking the saved chat")

                _ = viewModel.test_installPersistentSessionBinding(sessionID: nil, on: session)
                let newRow = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "First message of a new chat")
                session.appendItem(newRow)
                await viewModel.flushSave(for: tabID)
                let newSessionID = try XCTUnwrap(session.activeAgentSessionID, "The first save linked a new chat.")
                XCTAssertNotEqual(newSessionID, fixture.sessionID)
                let newName = "New chat renamed"
                viewModel.renameSession(tabID: tabID, to: newName)
                await viewModel.flushSave(for: tabID)
                let newChat = try await AgentSessionDataService.shared.loadAgentSession(id: newSessionID, for: fixture.workspace)
                XCTAssertEqual(newChat?.name, newName, "The new chat's second save wrote too.")
                XCTAssertEqual(newChat?.transcript.map { AgentTranscriptIO.workingSourceItems(from: $0).map(\.id) }, [newRow.id])
            }
        }

        /// An image that can't be copied adds an error row, so a load running meanwhile can't apply
        /// the saved chat. That load counts as failed, and no save may replace the file with the row.
        func testFailedImageAttachDuringALoadKeepsTheSavedChat() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                let missingImageURL = fixture.rootURL.appendingPathComponent("missing.png")
                viewModel.attachImages(tabID: tabID, urls: [missingImageURL])
                XCTAssertEqual(held.session.items.map(\.kind), [.error], "Precondition: the attach added its error row.")
                XCTAssertEqual(held.session.items.first?.text.hasPrefix("Failed to attach"), true, "Precondition: the image couldn't be copied.")

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                XCTAssertFalse(held.session.hasLoadedPersistedState, "Precondition: the load couldn't apply the saved chat.")
                XCTAssertEqual(viewModel.ui.transcript.snapshot.panePresentation, .unavailable)
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes)

                viewModel.retryTranscriptRestoration(tabID: tabID)
                await waitForActivations(2, in: fixture, description: "Retry finishes")
                assertSavedTranscriptPublished(fixture, held, expectedLoadCount: 2)
                // The load schedules a save for the attach, which this test doesn't cover.
                held.session.saveDebounceTask?.cancel()
            }
        }

        /// A message sent while the chat loads waits for the load. When that load fails, the
        /// message returns to the composer with the reason instead of running in a chat that holds
        /// none of its saved messages, and the saved file stays as it was.
        func testMessageSentDuringALoadThatFailsReturnsToTheComposer() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                var startedRunCount = 0
                viewModel.test_startAgentRunObserver = { _ in startedRunCount += 1 }
                let held = try await activateSelectedTabAndHoldPreparation(fixture)

                let draft = "Message sent while the chat loads"
                XCTAssertEqual(
                    viewModel.submitUserTurn(text: draft, tabID: tabID, rawDraftText: draft),
                    .submitted,
                    "Precondition: the message waits for the load."
                )
                XCTAssertTrue(held.session.hasPendingStartup, "Precondition: the waiting message holds a pending start.")

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the load finishes")
                try await waitUntil("the waiting message is settled") { !held.session.hasPendingStartup }

                XCTAssertTrue(held.session.hasCurrentRestorationFailure, "Precondition: the load failed.")
                XCTAssertEqual(viewModel.draftRestorationEvent?.tabID, tabID)
                XCTAssertEqual(viewModel.draftRestorationEvent?.text, draft)
                XCTAssertEqual(viewModel.draftRestorationEvent?.message, AgentModeViewModel.TabSession.savedChatLoadFailedMessage)
                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), draft)
                XCTAssertFalse(held.session.items.contains { $0.kind == .user }, "The message added no row.")
                XCTAssertEqual(startedRunCount, 0, "The message started no run.")
                XCTAssertFalse(held.session.runState.isActive)
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes)
            }
        }

        // MARK: - MCP and archiving

        /// A saved chat that an MCP caller resumes in a new tab keeps its name in the reply, in the
        /// tab, and in the file after the next save. The name comes from the file: the sidebar index
        /// can list the chat under the name of a tab that isn't linked to it.
        func testMCPResumeOfASavedChatInANewTabKeepsItsName() async throws {
            try await withSavedTabFixture(linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                fixture.gate.open()
                indexSavedChat(fixture.sessionID, tabID: fixture.tabID, name: "Saved", in: viewModel)

                let reply = try await makeAgentManageService(fixture.window).execute(args: [
                    "op": .string("resume_session"),
                    "session_id": .string(fixture.sessionID.uuidString)
                ])

                XCTAssertEqual(reply.objectValue?["name"], .string("Saved session"))
                let resumed = try XCTUnwrap(viewModel.mcpControlledSession(sessionID: fixture.sessionID))
                XCTAssertNotEqual(resumed.tabID, fixture.tabID, "Precondition: the resume made a tab.")
                XCTAssertEqual(fixture.window.workspaceManager.composeTab(with: resumed.tabID)?.name, "Saved session")
                resumed.isDirty = true
                await viewModel.flushSave(for: resumed.tabID)
                XCTAssertFalse(resumed.isDirty, "Precondition: the save reached the file.")
                try await assertFileHoldsSavedRow(fixture, named: "Saved session")
                await viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)
            }
        }

        /// `cleanup_sessions` deletes only chats that were started over MCP. A chat that a person started stays one
        /// after an MCP client resumed it.
        func testMCPCleanupLeavesAPersonsChatAfterAResume() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                _ = try await loadSavedChat(fixture)
                let service = makeAgentManageService(fixture.window)
                _ = try await service.execute(args: [
                    "op": .string("resume_session"),
                    "session_id": .string(fixture.sessionID.uuidString)
                ])
                let resumed = try XCTUnwrap(fixture.viewModel.mcpControlledSession(sessionID: fixture.sessionID))
                resumed.isDirty = true
                await fixture.viewModel.flushSave(for: resumed.tabID)
                let reply = try await cleanUpSessions([fixture.sessionID], using: service)
                let skipped = reply.objectValue?["skipped_sessions"]?.arrayValue?.first?.objectValue
                XCTAssertEqual(skipped?["reason"], .string("not_mcp_originated"))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
                await fixture.viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)
            }
        }

        /// A link that opens another chat in the tab writes the replaced chat in the background. A
        /// resume of that chat waits for the write before it takes the name, or the next save would
        /// bring the old name back.
        func testMCPResumeDuringTheChatsLastWriteTakesTheWrittenName() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let writes = PreparationGate()
                defer { writes.open() }
                _ = try await loadSavedChat(fixture)
                let linkedChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Linked")
                    .withItems([.user("Sent in the linked chat")])
                _ = try await AgentSessionDataService.shared.saveAgentSession(linkedChat, for: fixture.workspace)
                holdSaves(of: viewModel, at: writes)
                viewModel.renameSession(tabID: fixture.tabID, to: "Renamed just before")
                let linked = await viewModel.activateRoutedAgentSession(
                    tabID: fixture.tabID,
                    sessionID: linkedChat.id,
                    workspace: fixture.workspace
                )
                XCTAssertEqual(linked, .ready, "Precondition: the link opened the other chat.")
                try await waitUntil("the write starts") { writes.entryCount > 0 }

                let service = makeAgentManageService(fixture.window)
                let resuming = Task {
                    try await service.execute(args: [
                        "op": .string("resume_session"),
                        "session_id": .string(fixture.sessionID.uuidString)
                    ])
                }
                for _ in 0 ..< 200 {
                    await Task.yield()
                }
                writes.open()

                let reply = try await resuming.value
                XCTAssertEqual(reply.objectValue?["name"], .string("Renamed just before"))
                await viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)
            }
        }

        /// No agent process outlives the app, so after a relaunch `list_sessions` reports a chat that
        /// was saved during a run as idle, before anyone opens it. While another window runs the
        /// chat, it's listed with that run's state, even when the asked window has it open but idle.
        func testMCPListShowsASavedRunAsActiveOnlyWhileAWindowRunsIt() async throws {
            try await withSavedTabFixture { fixture in
                let savedOnly = UUID()
                let savedAndIndexed = UUID()
                for sessionID in [savedOnly, savedAndIndexed] {
                    _ = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(
                            id: sessionID,
                            workspaceID: fixture.workspace.id,
                            composeTabID: UUID(),
                            name: "Saved while running",
                            lastRunState: AgentSessionRunState.running.rawValue
                        ),
                        for: fixture.workspace
                    )
                }
                indexSavedChat(savedAndIndexed, tabID: UUID(), name: "Saved while running", lastRunState: .running, in: fixture.viewModel)
                let service = makeAgentManageService(fixture.window)
                func listedStates(filter: String? = nil) async throws -> [String: String] {
                    var args: [String: Value] = ["op": .string("list_sessions")]
                    args["state"] = filter.map(Value.string)
                    let reply = try await service.execute(args: args)
                    let sessions = try XCTUnwrap(reply.objectValue?["sessions"]?.arrayValue).compactMap(\.objectValue)
                    return Dictionary(uniqueKeysWithValues: sessions.compactMap { session in
                        guard let id = session["session_id"]?.stringValue else { return nil }
                        return (id, session["state"]?.stringValue ?? "none")
                    })
                }

                let afterRelaunch = try await listedStates()
                XCTAssertEqual(afterRelaunch, [
                    fixture.sessionID.uuidString: "completed",
                    savedOnly.uuidString: "idle",
                    savedAndIndexed.uuidString: "idle"
                ])
                let runningAfterRelaunch = try await listedStates(filter: "running")
                XCTAssertEqual(runningAfterRelaunch, [:])

                await withSecondWindow(fixture) { second in
                    for sessionID in [savedOnly, savedAndIndexed] {
                        let session = second.agentModeViewModel.session(for: UUID())
                        session.testInstallPersistentSessionBinding(sessionID: sessionID)
                        session.runState = .running
                    }
                    let bothRunning = [savedOnly.uuidString: "running", savedAndIndexed.uuidString: "running"]
                    let runningElsewhere = try await listedStates(filter: "running")
                    XCTAssertEqual(runningElsewhere, bothRunning)

                    let idleHere = fixture.viewModel.session(for: UUID())
                    idleHere.testInstallPersistentSessionBinding(sessionID: savedOnly)
                    let runningElsewhereAndOpenHere = try await listedStates(filter: "running")
                    XCTAssertEqual(runningElsewhereAndOpenHere, bothRunning)
                }
            }
        }

        /// Deleting a chat's file refuses every later save, so `cleanup_sessions` leaves a chat alone
        /// while any window runs it or is about to, or another window has it open, even if that window
        /// opens it during the cleanup. A closing window still finishes its runs, but nobody can continue
        /// an idle chat there.
        func testMCPCleanupLeavesChatsThatAnotherWindowUses() async throws {
            try await withSavedTabFixture { fixture in
                let running = UUID()
                let runningAndOpenHere = UUID()
                let aboutToStartHere = UUID()
                let idle = UUID()
                let openedDuringCleanup = UUID()
                let unused = UUID()
                let chats = [running, runningAndOpenHere, aboutToStartHere, idle, openedDuringCleanup, unused]
                var files: [UUID: URL] = [:]
                for sessionID in chats {
                    files[sessionID] = try await AgentSessionDataService.shared.saveAgentSession(
                        AgentSession(
                            id: sessionID,
                            workspaceID: fixture.workspace.id,
                            composeTabID: UUID(),
                            name: "Started by MCP",
                            lastRunState: AgentSessionRunState.completed.rawValue,
                            isMCPOriginated: true
                        ),
                        for: fixture.workspace
                    )
                }
                @MainActor @discardableResult
                func openChat(
                    _ sessionID: UUID,
                    in window: WindowState,
                    runState: AgentSessionRunState = .idle
                ) -> AgentModeViewModel.TabSession {
                    let session = window.agentModeViewModel.session(for: UUID())
                    session.testInstallPersistentSessionBinding(sessionID: sessionID)
                    session.isMCPOriginated = true
                    session.runState = runState
                    return session
                }
                let startupTicket = try XCTUnwrap(openChat(aboutToStartHere, in: fixture.window).installStartupTicketIfAbsent())
                defer { startupTicket.resolve(.cancelled) }

                await withSecondWindow(fixture) { second in
                    openChat(running, in: second, runState: .running)
                    openChat(runningAndOpenHere, in: second, runState: .running)
                    openChat(runningAndOpenHere, in: fixture.window)
                    openChat(idle, in: second)
                    let live = AgentManageMCPToolService.CleanupDependencies.live
                    let service = makeAgentManageService(fixture.window, cleanupDependencies: .init(
                        loadPersistedMetadata: live.loadPersistedMetadata,
                        loadPersistedSession: { sessionID, workspace in
                            let session = try await live.loadPersistedSession(sessionID, workspace)
                            if sessionID == openedDuringCleanup {
                                openChat(openedDuringCleanup, in: second)
                            }
                            return session
                        },
                        finalizePersistedReferences: live.finalizePersistedReferences,
                        checkCancellation: live.checkCancellation
                    ))
                    // The reason for each chat the cleanup skipped, and "deleted" for the others.
                    func cleanUp(_ sessionIDs: [UUID]) async throws -> [UUID: String] {
                        let reply = try await cleanUpSessions(sessionIDs, using: service)
                        var outcomes: [UUID: String] = [:]
                        for key in ["skipped_sessions", "deleted_sessions"] {
                            for entry in try XCTUnwrap(reply.objectValue?[key]?.arrayValue).compactMap(\.objectValue) {
                                let id = try XCTUnwrap(entry["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                                outcomes[id] = entry["reason"]?.stringValue ?? "deleted"
                            }
                        }
                        return outcomes
                    }
                    func remainingFiles() -> Set<UUID> {
                        Set(files.filter { FileManager.default.fileExists(atPath: $0.value.path) }.keys)
                    }

                    let whileOpen = try await cleanUp(chats)
                    XCTAssertEqual(whileOpen, [
                        running: "skipped_active",
                        runningAndOpenHere: "skipped_active",
                        aboutToStartHere: "skipped_active",
                        idle: "open_in_another_window",
                        openedDuringCleanup: "open_in_another_window",
                        unused: "deleted"
                    ])
                    XCTAssertEqual(remainingFiles(), [running, runningAndOpenHere, aboutToStartHere, idle, openedDuringCleanup])

                    WindowStatesManager.shared.unregisterWindowState(second)
                    let whileClosing = try await cleanUp([running, idle])
                    XCTAssertEqual(whileClosing, [running: "skipped_active", idle: "deleted"])
                    XCTAssertEqual(remainingFiles(), [running, runningAndOpenHere, aboutToStartHere, openedDuringCleanup])
                }
            }
        }

        /// An MCP caller that resumes a chat whose file can't be read gets the reason, not a tab
        /// that holds none of the chat. The tab made for the resume goes away again and the file
        /// stays as it was. The file is matched to a tab by the tab ID it was saved under, and the
        /// resume's tab has a new ID.
        func testMCPResumeOfAChatThatCouldNotBeLoadedKeepsItsFile() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let workspaceID = fixture.workspace.id
                fixture.gate.open()
                var resumeTabID: UUID?
                viewModel.test_setAfterDurableChildTabCreation {
                    resumeTabID = fixture.window.workspaceManager.workspace(withID: workspaceID)?.composeTabs
                        .first { $0.activeAgentSessionID == fixture.sessionID }?.id
                }
                defer { viewModel.test_setAfterDurableChildTabCreation(nil) }

                await assertRefused(AgentModeViewModel.TabSession.savedChatLoadFailedMessage, "resuming the chat") {
                    let resumed = try await viewModel.mcpResolveOrCreateSessionTarget(
                        tabID: nil,
                        sessionID: fixture.sessionID,
                        createIfNeeded: true,
                        sessionName: nil,
                        expectedWorkspaceID: workspaceID
                    )
                    // Only an unexpected success gets here. Its tab must not outlive the test.
                    await viewModel.mcpDiscardSessionTarget(resumed)
                }

                let createdTabID = try XCTUnwrap(resumeTabID, "Precondition: the resume made a tab.")
                XCTAssertNotEqual(createdTabID, fixture.tabID, "The resume's tab has a new ID, so the file's tab ID can't match it.")
                XCTAssertNil(viewModel.sessions[createdTabID], "The resume's session is gone.")
                let tabsAfter = fixture.window.workspaceManager.workspace(withID: workspaceID)?.composeTabs ?? []
                XCTAssertFalse(tabsAfter.contains { $0.id == createdTabID }, "The resume's tab is gone.")
                XCTAssertNil(viewModel.mcpControlledSession(sessionID: fixture.sessionID))
                let hasRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: fixture.sessionID)
                XCTAssertFalse(hasRegistration, "The refusal registered no control.")
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes, "The saved file is untouched.")
            }
        }

        /// A chat that couldn't be loaded can't be an MCP target, be put under MCP control, or be
        /// configured, and no refused call leaves control behind.
        func testMCPDoesNotTargetControlOrConfigureAChatThatCouldNotBeLoaded() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let sessionID = fixture.sessionID
                let held = try await activateSelectedTabAndFailLoad(fixture)
                let message = AgentModeViewModel.TabSession.savedChatLoadFailedMessage
                let agentBefore = held.session.selectedAgent
                let effortBefore = held.session.selectedReasoningEffortRaw

                await assertRefused(message, "targeting the chat") {
                    let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                        tabID: tabID,
                        sessionID: sessionID,
                        createIfNeeded: false,
                        sessionName: nil,
                        expectedWorkspaceID: fixture.workspace.id
                    )
                    // Only an unexpected success gets here. Its tab must not outlive the test.
                    await viewModel.mcpDiscardSessionTarget(target)
                }
                await assertRefused(message, "putting the chat under control") {
                    try await viewModel.mcpActivateControlContext(
                        forTabID: tabID,
                        sessionID: sessionID,
                        originatingConnectionID: nil
                    )
                }
                await assertRefused(message, "configuring the chat") {
                    try await viewModel.mcpConfigureSession(
                        tabID: tabID,
                        agentRaw: nil,
                        modelRaw: nil,
                        reasoningEffortRaw: "high"
                    )
                }

                XCTAssertNil(held.session.mcpControlContext)
                XCTAssertNil(viewModel.mcpControlledSession(sessionID: sessionID))
                let hasRegistration = await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
                XCTAssertFalse(hasRegistration, "A refused activation registered control.")
                XCTAssertEqual(held.session.selectedAgent, agentBefore)
                XCTAssertEqual(held.session.selectedReasoningEffortRaw, effortBefore, "The refused configuration was applied.")
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes)
            }
        }

        /// An instruction for a controlled chat whose Retry is running is refused up front. Before,
        /// it was accepted and reported as a started run, took the user's tagged file with it, and
        /// the failed load then dropped it.
        func testMCPInstructionIsRefusedWhileARetryOfAFailedChatRuns() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                var startedRunCount = 0
                viewModel.test_startAgentRunObserver = { _ in startedRunCount += 1 }
                let held = try await activateSelectedTabAndFailLoad(fixture)
                await installMCPControl(on: held.session, sessionID: fixture.sessionID)

                let draft = "Draft the user is typing"
                let taggedPath = "Sources/Tagged.swift"
                viewModel.storeDraftText(for: tabID, draft)
                viewModel.addPendingTaggedFile(tabID: tabID, relativePath: taggedPath)
                fixture.gate.close()
                viewModel.retryTranscriptRestoration(tabID: tabID)
                try await waitUntil("Retry's load reaches preparation") { fixture.gate.entryCount == 2 }
                XCTAssertNotNil(held.session.persistedLoadTask, "Precondition: Retry's load is running.")

                await assertRefused(AgentModeViewModel.TabSession.savedChatLoadingMessage, "the instruction") {
                    _ = try await viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "Continue from where you stopped",
                        allowStartingRun: true
                    )
                }
                fixture.gate.open()
                await waitForActivations(2, in: fixture, description: "Retry finishes")

                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), draft)
                XCTAssertEqual(held.session.pendingTaggedFileAttachments.map(\.relativePath), [taggedPath], "The refused instruction took the user's attachment.")
                XCTAssertFalse(held.session.items.contains { $0.kind == .user }, "The instruction added no row.")
                XCTAssertEqual(startedRunCount, 0, "The instruction started no run.")
                XCTAssertFalse(held.session.runState.isActive)
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes)
                await viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)
            }
        }

        /// A new /goal sent while a healthy Codex chat loads is refused, over MCP or not. Its row would
        /// make the load of the saved chat fail.
        func testNewGoalDuringALoadIsRefusedAndTheLoadSucceeds() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                held.session.selectedAgent = .codexExec
                XCTAssertEqual(
                    viewModel.submitUserTurn(text: "/goal Make the build pass", tabID: fixture.tabID),
                    .blocked(message: AgentModeViewModel.TabSession.savedChatLoadingMessage),
                    "The /goal command outside MCP"
                )
                await installMCPControl(on: held.session, sessionID: fixture.sessionID)

                await assertRefused(AgentModeViewModel.TabSession.savedChatLoadingMessage, "the /goal command") {
                    _ = try await viewModel.mcpDispatchInstruction(
                        sessionID: fixture.sessionID,
                        text: "/goal Make the build pass",
                        allowStartingRun: true
                    )
                }
                XCTAssertEqual(held.session.items.map(\.id), [], "The refused command added a row to the loading chat.")

                fixture.gate.open()
                await waitForActivations(1, in: fixture, description: "the held load finishes")
                XCTAssertTrue(held.session.hasLoadedPersistedState, "The load of the saved chat succeeded.")
                XCTAssertEqual(held.session.items.map(\.id), [fixture.savedRowID])
                await viewModel.mcpDeactivateControlContext(sessionID: fixture.sessionID, cleanupSessionStore: true)
            }
        }

        /// Reading the transcript of a chat that couldn't be loaded says so. Before, it returned an
        /// empty chat, which reads as a chat that never had a message.
        func testMCPTranscriptReadsOfAChatThatCouldNotBeLoadedRefuse() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let held = try await activateSelectedTabAndFailLoad(fixture)
                let service = makeAgentManageService(fixture.window)

                for op in ["get_log", "extract_handoff"] {
                    await assertRefused(AgentModeViewModel.TabSession.savedChatLoadFailedMessage, op) {
                        _ = try await service.execute(args: [
                            "op": .string(op),
                            "session_id": .string(fixture.sessionID.uuidString)
                        ])
                    }
                }
            }
        }

        /// Archiving a chat that is still loading waits for the load, so the edits made meanwhile
        /// reach the file the archive keeps. The same goes for a Retry that is running after a
        /// failed load. Without the wait, archiving finishes at once and drops them.
        func testArchivingAChatThatIsLoadingKeepsTheEditsMadeMeanwhile() async throws {
            for isRetry in [false, true] {
                let label = isRetry ? "during a Retry" : "during the first load"
                try await withSavedTabFixture(savedFile: isRetry ? .unreadable : .oneRow, selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let tabID = fixture.tabID
                    let held = try await activateSelectedTabAndHoldPreparation(fixture)
                    if isRetry {
                        fixture.gate.open()
                        await waitForActivations(1, in: fixture, description: "the first load finishes")
                        XCTAssertTrue(held.session.hasCurrentRestorationFailure, "Precondition: the load failed.")
                        try fixture.savedFileBytes.write(to: fixture.savedFileURL)
                        fixture.gate.close()
                        viewModel.retryTranscriptRestoration(tabID: tabID)
                        try await waitUntil("Retry's load reaches preparation") { fixture.gate.entryCount == 2 }
                    }
                    let newName = "Renamed while loading"
                    viewModel.renameSession(tabID: tabID, to: newName)

                    var archiveHasFinished = false
                    let archive = Task {
                        defer { archiveHasFinished = true }
                        return await fixture.prompt.stashTab(tabID)
                    }
                    // Gives archiving time to finish, which it must not do while the load is held.
                    for _ in 0 ..< 200 {
                        await Task.yield()
                    }
                    XCTAssertFalse(archiveHasFinished, "Archiving didn't wait \(label).")
                    fixture.gate.open()
                    let report = await archive.value

                    XCTAssertEqual(report.rejections, [], label)
                    XCTAssertEqual(report.removedComposeTabIDs, [tabID], "The chat was archived \(label).")
                    try await assertFileHoldsSavedRow(fixture, named: newName)
                }
            }
        }

        /// A chat that couldn't be loaded is archived as it is: archiving doesn't wait for another
        /// load of it, and the file stays as it was. The file can't take an unsent message either, so
        /// the archive is refused while there is one, also if it was typed while the archive waited for
        /// another chat.
        func testArchivingAChatThatCouldNotBeLoadedLeavesItsFile() async throws {
            try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let held = try await activateSelectedTabAndFailLoad(fixture)
                viewModel.renameSession(tabID: tabID, to: "Renamed after the failed load")
                XCTAssertTrue(held.session.isDirty, "Precondition: the rename isn't saved.")

                let image = AgentImageAttachment(source: .url("https://example.invalid/unsent.png"))
                let file = AgentTaggedFileAttachment(relativePath: "Sources/Tagged.swift", displayName: "Tagged.swift")
                let unsent: [(label: String, stage: () -> Void)] = [
                    ("text", { viewModel.storeEditorDraftText(for: tabID, "Typed after the failed load") }),
                    ("an image", { held.session.pendingImageAttachments = [image] }),
                    ("a tagged file", { held.session.pendingTaggedFileAttachments = [file] })
                ]
                for (label, stage) in unsent {
                    stage()
                    let message = held.session.unsentMessage
                    let refused = await fixture.prompt.stashTab(tabID)
                    XCTAssertEqual(refused.rejections.map(\.message), [AgentModeViewModel.TabSession.savedChatLoadFailedMessage], label)
                    XCTAssertEqual(refused.removedComposeTabIDs, [], label)
                    XCTAssertTrue(viewModel.sessions[tabID] === held.session, label)
                    XCTAssertEqual(held.session.unsentMessage, message, label)
                    viewModel.storeEditorDraftText(for: tabID, "")
                    held.session.pendingImageAttachments = []
                    held.session.pendingTaggedFileAttachments = []
                }

                // The archive goes through the chats by tab ID, so this one comes last.
                let otherTabID = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"))
                let manager = fixture.window.workspaceManager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[index].composeTabs.append(ComposeTabState(id: otherTabID, name: "Other"))
                fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                    manager.workspaces[index].composeTabs,
                    activeComposeTabID: tabID
                )
                let other = viewModel.session(for: otherTabID)
                other.appendItem(.user("Not saved yet", sequenceIndex: other.nextSequenceIndex))
                other.isDirty = true
                let writes = PreparationGate()
                defer { writes.open() }
                holdSaves(of: viewModel, at: writes)
                let archive = Task { await fixture.prompt.stashComposeTabs(withIDs: [tabID, otherTabID]) }
                try await waitUntil("the archive saves the other chat") { writes.entryCount == 1 }
                viewModel.storeEditorDraftText(for: tabID, "Typed during the archive")
                writes.open()
                let refused = await archive.value
                XCTAssertEqual(refused.removedComposeTabIDs, [])
                XCTAssertEqual(refused.rejections.count, 1)
                XCTAssertEqual(viewModel.sessions[tabID]?.draftText, "Typed during the archive")
                viewModel.storeEditorDraftText(for: tabID, "")

                let report = await fixture.prompt.stashTab(tabID)

                XCTAssertEqual(report.rejections, [])
                XCTAssertEqual(report.removedComposeTabIDs, [tabID], "The chat was archived.")
                XCTAssertEqual(fixture.gate.entryCount, 1, "Archiving started no other load.")
                XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes)
            }
        }

        /// Cmd-W and the menu of the chat's title show why a chat isn't stashed, and nothing when it is.
        func testStashingFromTheWindowShowsWhyItIsRefused() async throws {
            for usesMenu in [true, false] {
                let label = usesMenu ? "title menu" : "Cmd-W"
                try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                    let window = fixture.window
                    _ = try await activateSelectedTabAndFailLoad(fixture)
                    window.setAgentTitlebarAccessoryVisible(true) {}
                    // Cmd-W does nothing to the only tab.
                    let manager = window.workspaceManager
                    let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                    manager.workspaces[index].composeTabs.append(ComposeTabState(name: "Other"))
                    fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                        manager.workspaces[index].composeTabs,
                        activeComposeTabID: fixture.tabID
                    )
                    var warnings: [String] = []
                    window.test_warningObserver = { warnings.append($1) }
                    var finished = 0
                    window.test_stashDidFinish = { finished += 1 }
                    @MainActor func stash() throws {
                        guard usesMenu else { return window.closeActiveComposeTabFromShortcut() }
                        let target = try XCTUnwrap(window.agentChatTitleClusterMenuSnapshot()?.target, label)
                        window.agentChatTitleClusterMenuActions().stash(target)
                    }

                    fixture.viewModel.storeEditorDraftText(for: fixture.tabID, "Typed after the failed load")
                    try stash()
                    try await waitUntil("the command was refused (\(label))") { finished == 1 }
                    XCTAssertEqual(warnings, [AgentModeViewModel.TabSession.savedChatLoadFailedMessage], label)

                    fixture.viewModel.storeEditorDraftText(for: fixture.tabID, "")
                    try stash()
                    try await waitUntil("the command has finished (\(label))") { finished == 2 }
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs.map(\.tab.id), [fixture.tabID], label)
                    XCTAssertEqual(warnings.count, 1, label)
                }
            }
        }

        /// The app saves the chat on screen with every save of the workspace, and it changes settings of
        /// a chat by itself. Neither stops an archive that is saving the chats, and the files get both.
        func testArchivingGoesOnWhenTheAppSavesOrConfiguresTheChatsMeanwhile() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let first = try await loadSavedChat(fixture).session
                let newTabID = await viewModel.createAndActivateSessionTab()
                let second = try await viewModel.ensureSessionReady(tabID: XCTUnwrap(newTabID))
                viewModel.renameSession(tabID: first.tabID, to: "Renamed")
                viewModel.storeEditorDraftText(for: second.tabID, "Not sent yet")
                var isStashing = true
                var changes = 0
                var files: [UUID: AgentSession] = [:]
                viewModel.test_setAgentSessionSaver { [weak viewModel] chat, workspace, itemCount in
                    // The archive's first saves meet another save and a new setting.
                    if let viewModel, isStashing, changes < 4 {
                        try await viewModel.flushSave(for: XCTUnwrap(chat.composeTabID))
                        changes += 1
                        for session in [first, second] {
                            session.selectedReasoningEffortRaw = "changed \(changes)"
                            session.isDirty = true
                        }
                    }
                    let url = try await AgentSessionDataService.shared.saveAgentSession(
                        chat,
                        for: workspace,
                        preparation: .alreadyCanonicalTranscript,
                        trustedCanonicalItemCount: itemCount
                    )
                    files[chat.id] = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: url))
                    return url
                }

                let report = await fixture.prompt.stashComposeTabs(withIDs: [first.tabID, second.tabID])
                isStashing = false

                XCTAssertEqual(report.rejections, [])
                XCTAssertEqual(report.removedComposeTabIDs, [first.tabID, second.tabID])
                try await waitUntil("both files hold the last setting") {
                    files.count == 2 && files.values.allSatisfy { $0.agentReasoningEffort == "changed \(changes)" }
                }
                XCTAssertEqual(files.values.compactMap(\.unsentMessage?.text), ["Not sent yet"])
                XCTAssertEqual(try savedChat(fixture).name, "Renamed")
            }
        }

        /// A setting changes while the archive saves the chat, and the reply goes on. Then the last save fails,
        /// or more of the reply comes with each of three saves. The chat stays open with everything, and its
        /// run ends. The window says why, the list keeps the old setting if no save got the new one, and a
        /// new run can use the tab.
        func testAChatStaysOpenIfTheArchiveCannotSaveAllOfIt() async throws {
            for replyGoesOn in [false, true] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let label = "the reply goes on: \(replyGoesOn)"
                    let viewModel = fixture.viewModel
                    let window = fixture.window
                    let tabID = fixture.tabID
                    let session = try await loadSavedChat(fixture).session
                    let recorder = StartupTestClaudeRecorder()
                    session.selectedAgent = .claudeCode
                    session.claudeController = recorder.makeRuntime(runID: UUID())
                    if replyGoesOn {
                        session.runState = .running
                    }
                    let manager = window.workspaceManager
                    addOtherTab(to: fixture)
                    viewModel.storeEditorDraftText(for: tabID, "Typed")
                    var saves = 0
                    var reply = ""
                    var hasFinished = false
                    viewModel.test_setAgentSessionSaver { chat, workspace, itemCount in
                        saves += 1
                        if saves == 1 {
                            session.selectedReasoningEffortRaw = "changed"
                            session.isDirty = true
                        } else if !replyGoesOn {
                            throw CocoaError(.fileWriteOutOfSpace)
                        }
                        if saves == 1 || session.runState == .running, saves <= 8 {
                            reply += "\(saves)"
                            session.pendingAssistantDelta += "\(saves)"
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(
                            chat, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: itemCount
                        )
                    }
                    window.setAgentTitlebarAccessoryVisible(true) {}
                    var warnings: [String] = []
                    window.test_warningObserver = { warnings.append($1) }
                    window.test_stashDidFinish = { hasFinished = true }

                    window.closeActiveComposeTabFromShortcut()
                    try await waitUntil("the command has finished (\(label))") { hasFinished }

                    XCTAssertEqual(reply, replyGoesOn ? "1234" : "1", "The first save and three more. \(label)")
                    let stopped = replyGoesOn ? " Its run was stopped." : ""
                    XCTAssertEqual(warnings, ["The chat couldn't be saved, so it's still open." + stopped], label)
                    XCTAssertFalse(session.runState.isActive, label)
                    XCTAssertEqual(recorder.shutdownsStarted, 1, label)
                    XCTAssertTrue(viewModel.sessions[tabID] === session, label)
                    XCTAssertTrue(session.isSavedChatLoaded, label)
                    let shown = session.items.filter { $0.kind == .assistant }.map(\.text).joined()
                    XCTAssertEqual(shown + session.pendingAssistantDelta, reply, label)
                    let workspace = try XCTUnwrap(manager.activeWorkspace)
                    XCTAssertTrue(workspace.composeTabs.contains { $0.id == tabID }, label)
                    XCTAssertEqual(workspace.stashedTabs.map(\.tab.id), [], label)
                    if !replyGoesOn {
                        XCTAssertNotEqual(viewModel.ownerValidatedSessionIndex[fixture.sessionID]?.agentReasoningEffortRaw, "changed")
                    }
                    try await assertANewRunCanUseTheTab(of: session, in: window)
                }
            }
        }

        /// The connection of a new run can name the chat and ask a question in its tab.
        private func assertANewRunCanUseTheTab(of session: AgentModeViewModel.TabSession, in window: WindowState) async throws {
            let server = window.mcpServer
            let connectionID = UUID()
            session.runState = .running
            XCTAssertTrue(window.promptManager.renameComposeTab(session.tabID, to: "T2"))
            try server.installTabContext(
                clientID: connectionID.uuidString,
                clientName: nil,
                windowID: window.windowID,
                snapshot: XCTUnwrap(window.workspaceManager.composeTab(with: session.tabID)),
                runID: UUID()
            )
            await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: connectionID)
            let tools = await server.windowMCPTools
            let setStatus = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.setStatus })
            let askUser = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.askUser })

            let status = try await ServerNetworkManager.$currentConnectionID.withValue(connectionID) {
                try await setStatus(["session_name": "Named by a new run"])
            }
            XCTAssertEqual(status.objectValue?["session_name"], "Named by a new run")
            let question = Task {
                try await ServerNetworkManager.$currentConnectionID.withValue(connectionID) {
                    try await askUser(["question": "Which one?"])
                }
            }
            try await waitUntil("the chat shows the question") { session.pendingAskUser != nil }
            question.cancel()
            _ = try? await question.value
            session.runState = .completed
            server.purgeClosedTabContext(tabID: session.tabID)
            await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connectionID)
        }

        /// The archived tab disappears while the stash still saves its chat, and the save fails. The chat ends
        /// with its run, and nothing says that it's still open.
        func testAChatDeletedDuringTheArchivesFailedSaveIsDropped() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let manager = fixture.window.workspaceManager
                let tabID = fixture.tabID
                let session = try await loadSavedChat(fixture).session
                let recorder = StartupTestClaudeRecorder()
                session.selectedAgent = .claudeCode
                session.claudeController = recorder.makeRuntime(runID: UUID())
                session.runState = .running
                addOtherTab(to: fixture)
                viewModel.storeEditorDraftText(for: tabID, "Typed")
                let lastSave = PreparationGate()
                defer { lastSave.open() }
                var saves = 0
                viewModel.test_setAgentSessionSaver { chat, workspace, itemCount in
                    saves += 1
                    guard saves == 1 else {
                        await lastSave.enterAndWait()
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                    session.selectedReasoningEffortRaw = "changed"
                    session.isDirty = true
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        chat, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: itemCount
                    )
                }
                let archive = Task { await fixture.prompt.stashTab(tabID) }
                try await waitUntil("the archive saves the chat once more") { lastSave.entryCount == 1 }
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                manager.workspaces[index].stashedTabs.removeAll { $0.tab.id == tabID }

                lastSave.open()
                let report = await archive.value

                XCTAssertEqual(report.cleanupIssues.map(\.message), [])
                XCTAssertNil(viewModel.sessions[tabID])
                XCTAssertFalse(session.runState.isActive)
                XCTAssertEqual(recorder.shutdownsStarted, 1)
            }
        }

        /// I restore a chat from the archive while the stash still saves it, and a run starts. The stash leaves
        /// the chat and its run alone.
        func testAChatRestoredDuringTheArchivesLastSaveKeepsItsRun() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let manager = fixture.window.workspaceManager
                let tabID = fixture.tabID
                let session = try await loadSavedChat(fixture).session
                addOtherTab(to: fixture)
                viewModel.storeEditorDraftText(for: tabID, "Typed")
                let lastSave = PreparationGate()
                defer { lastSave.open() }
                var saves = 0
                viewModel.test_setAgentSessionSaver { chat, workspace, itemCount in
                    saves += 1
                    if saves == 1 {
                        session.selectedReasoningEffortRaw = "changed"
                        session.isDirty = true
                    } else {
                        await lastSave.enterAndWait()
                    }
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        chat, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: itemCount
                    )
                }
                let archive = Task { await fixture.prompt.stashTab(tabID) }
                try await waitUntil("the archive saves the chat once more") { lastSave.entryCount == 1 }
                let archivedTab = try XCTUnwrap(manager.activeWorkspace?.stashedTabs.first { $0.tab.id == tabID })
                await fixture.prompt.unstashTab(archivedTab.id)
                let recorder = StartupTestClaudeRecorder()
                session.selectedAgent = .claudeCode
                session.claudeController = recorder.makeRuntime(runID: UUID())
                session.runState = .running

                lastSave.open()
                let report = await archive.value

                XCTAssertTrue(report.cleanupIssues.isEmpty, "\(report.cleanupIssues)")
                XCTAssertTrue(viewModel.sessions[tabID] === session)
                XCTAssertEqual(session.runState, .running)
                XCTAssertEqual(recorder.shutdownsStarted, 0)
                XCTAssertNotNil(manager.composeTab(with: tabID))
                session.runState = .completed
            }
        }

        /// The end of a running reply waits a moment before it joins the rows. A stash that goes on
        /// although the app saved the chat again has to write it too.
        func testArchivingARunningChatKeepsTheBufferedReply() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let messageID = try await sendMessageThatIsNotSaved(fixture)
                let session = try XCTUnwrap(viewModel.sessions[fixture.tabID])
                session.selectedAgent = .claudeCode
                let writes = PreparationGate()
                defer { writes.open() }
                holdSaves(of: viewModel, at: writes)
                let archive = Task { await fixture.prompt.stashTab(fixture.tabID) }
                try await waitUntil("the archive saves the chat") { writes.entryCount == 1 }
                session.pendingAssistantDelta = "Still buffered"
                await viewModel.flushSave(for: fixture.tabID)
                writes.open()

                let report = await archive.value

                XCTAssertEqual(report.rejections, [])
                await AgentSavedChats.shared.waitForAllWrites()
                let onDisk = try savedChat(fixture)
                XCTAssertEqual(try userMessages(in: onDisk), [fixture.savedRowID, messageID])
                XCTAssertEqual(try replies(in: onDisk), ["Still buffered"])
            }
        }

        // MARK: - Archive list

        /// A new chat has no rows, so only an unsent message tells the archive to list it, as it lists a
        /// chat with messages. That has to hold at once, and after a relaunch that rebuilds the index
        /// from the chats' files. A tab without a chat gets one for its message, also if the tab was never in
        /// front and its text is kept without a session. Without a message it gets neither a chat nor a file.
        func testArchiveListsANewChatOnlyWithAnUnsentMessage() async throws {
            typealias Stage = (_ viewModel: AgentModeViewModel, _ tabID: UUID, _ imageURL: URL) -> Void
            let cases: [(label: String, isListed: Bool, stage: Stage)] = [
                ("text", true, { viewModel, tabID, _ in viewModel.storeEditorDraftText(for: tabID, "Not sent yet") }),
                ("an image", true, { viewModel, tabID, imageURL in viewModel.attachImages(tabID: tabID, urls: [imageURL]) }),
                ("a tagged file", true, { viewModel, tabID, _ in
                    viewModel.addPendingTaggedFile(tabID: tabID, relativePath: "Sources/Tagged.swift")
                }),
                ("only a workflow", false, { viewModel, tabID, _ in
                    viewModel.session(for: tabID).selectedWorkflow = AgentWorkflow.review.definition
                }),
                ("only blanks", false, { viewModel, tabID, _ in viewModel.session(for: tabID).draftText = " \n" }),
                ("nothing", false, { _, _, _ in })
            ]
            try await withSavedTabFixture(selectsTab: true) { fixture in
                _ = try await loadSavedChat(fixture)
                let viewModel = fixture.viewModel
                let imageURL = fixture.rootURL.appendingPathComponent("unsent.png")
                try Data("unsent".utf8).write(to: imageURL)
                var imageCopies: [String] = []
                defer { imageCopies.forEach { try? FileManager.default.removeItem(atPath: $0) } }
                var labels: [UUID: String] = [:]
                var expected: [String] = []
                var unusedTabIDs: Set<UUID> = []
                for hasChat in [true, false] {
                    for testCase in cases {
                        let label = testCase.label + (hasChat ? "" : ", no chat")
                        let newTabID = if hasChat {
                            await viewModel.createAndActivateSessionTab()
                        } else {
                            await fixture.prompt.createBackgroundComposeTab(strategy: .blank)?.id
                        }
                        let tabID = try XCTUnwrap(newTabID, label)
                        testCase.stage(viewModel, tabID, imageURL)
                        imageCopies += (viewModel.sessions[tabID]?.pendingImageAttachments ?? []).compactMap { image in
                            guard case let .localFile(path) = image.source else { return nil }
                            return path
                        }
                        if label == "text, no chat" {
                            XCTAssertNil(viewModel.sessions[tabID], "Precondition: the text is kept without a session.")
                        }
                        let archived = await fixture.prompt.stashTab(tabID)
                        XCTAssertEqual(archived.removedComposeTabIDs, [tabID], "Precondition: the tab with \(label) was archived.")
                        labels[tabID] = label
                        if testCase.isListed {
                            expected.append(label)
                        } else if !hasChat {
                            unusedTabIDs.insert(tabID)
                        }
                    }
                }
                XCTAssertEqual(imageCopies.count, 2, "Precondition: the images are attached.")
                _ = await fixture.prompt.stashTab(fixture.tabID)
                labels[fixture.tabID] = "messages"
                expected.append("messages")

                @MainActor func assertArchive(of window: WindowState, _ moment: String) throws {
                    let archivedTabs = try XCTUnwrap(window.workspaceManager.activeWorkspace).stashedTabs
                    XCTAssertEqual(archivedTabs.count, labels.count, "Precondition: every chat is archived \(moment).")
                    let listed = window.agentModeViewModel.filteredArchivedSessionTabs(archivedTabs)
                    XCTAssertEqual(listed.map { labels[$0.tab.id] }, expected, moment)
                    for stashed in listed {
                        let found = window.agentModeViewModel.filteredArchivedSessionTabs(archivedTabs, searchText: stashed.tab.name)
                        XCTAssertTrue(found.contains { $0.id == stashed.id }, "Search finds \(stashed.tab.name) \(moment)")
                    }
                }
                try assertArchive(of: fixture.window, "at once")

                await AgentSavedChats.shared.waitForAllWrites()
                let folder = fixture.savedFileURL.deletingLastPathComponent()
                let savedTabIDs = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).compactMap {
                    try? JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: $0)).composeTabID
                }
                XCTAssertTrue(savedTabIDs.contains(fixture.tabID), "Precondition: the chats' files can be read.")
                XCTAssertTrue(unusedTabIDs.isDisjoint(with: savedTabIDs), "An unused tab gets no file.")
                let unused = fixture.window.workspaceManager.activeWorkspace?.stashedTabs.filter { unusedTabIDs.contains($0.tab.id) }
                XCTAssertEqual(unused?.compactMap(\.tab.activeAgentSessionID), [], "An unused tab gets no chat.")

                try await withWindowAfterIndexRebuild(fixture) { second in
                    try assertArchive(of: second, "after a relaunch")
                    for label in ["text", "text, no chat"] {
                        let tabID = try XCTUnwrap(labels.first { $0.value == label }?.key)
                        _ = await second.promptManager.restoreStashedComposeTab(containingTabID: tabID)
                        let reopened = await second.agentModeViewModel.ensureSessionReady(tabID: tabID)
                        XCTAssertEqual(
                            second.agentModeViewModel.mergeDraftForEditor(tabID: tabID, editorText: nil), "Not sent yet", label
                        )
                        XCTAssertTrue(reopened.items.isEmpty, "Nothing was sent: \(label).")
                    }
                }
            }
        }

        /// If the app saves or configures a new chat during the archive's save, the chat is written once more
        /// when it's dropped. The archive lists it at once then too, with the last setting.
        func testArchiveListsANewChatThatChangedDuringItsSave() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                _ = try await loadSavedChat(fixture)
                let newTabID = await viewModel.createAndActivateSessionTab()
                let session = try await viewModel.ensureSessionReady(tabID: XCTUnwrap(newTabID))
                viewModel.storeEditorDraftText(for: session.tabID, "Not sent yet")
                var isStashing = true
                var changes = 0
                viewModel.test_setAgentSessionSaver { [weak viewModel] chat, workspace, itemCount in
                    if let viewModel, isStashing, changes < 2 {
                        changes += 1
                        await viewModel.flushSave(for: session.tabID)
                        session.selectedReasoningEffortRaw = UUID().uuidString
                        session.isDirty = true
                    }
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        chat,
                        for: workspace,
                        preparation: .alreadyCanonicalTranscript,
                        trustedCanonicalItemCount: itemCount
                    )
                }

                let report = await fixture.prompt.stashTab(session.tabID)
                isStashing = false

                XCTAssertEqual(report.removedComposeTabIDs, [session.tabID], "Precondition: the chat was archived.")
                let archived = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace).stashedTabs
                XCTAssertEqual(viewModel.filteredArchivedSessionTabs(archived).map(\.tab.id), [session.tabID])
                let entries = viewModel.ownerValidatedSessionIndex.values.filter { $0.tabID == session.tabID }
                XCTAssertEqual(entries.map(\.agentReasoningEffortRaw), [session.selectedReasoningEffortRaw])
            }
        }

        /// The index has no entry for a file the app can't read. The archive lists the chat under its
        /// tab's name, and opening it from the sidebar or the navigation list shows that it failed to load.
        func testArchiveListsAChatWhoseFileCannotBeRead() async throws {
            for opensFromSidebar in [true, false] {
                let label = opensFromSidebar ? "from the sidebar" : "from the navigation list"
                try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    _ = try await activateSelectedTabAndFailLoad(fixture)
                    let archived = await fixture.prompt.stashTab(tabID)
                    XCTAssertEqual(archived.removedComposeTabIDs, [tabID], "Precondition: the chat was archived.")

                    try await withWindowAfterIndexRebuild(fixture) { second in
                        let viewModel = second.agentModeViewModel
                        let archivedTabs = try XCTUnwrap(second.workspaceManager.activeWorkspace).stashedTabs
                        XCTAssertEqual(viewModel.filteredArchivedSessionTabs(archivedTabs, searchText: "Saved").map(\.tab.id), [tabID], label)

                        if opensFromSidebar {
                            try await second.promptManager.unstashTab(XCTUnwrap(archivedTabs.first).id)
                        } else {
                            let items = AgentNavigationHUDSnapshotBuilder.allAgentsSnapshot(currentWindow: second).items
                            let item = try XCTUnwrap(items.first { $0.isArchived && $0.tabID == tabID }, label)
                            await AgentNavigationHUDViewModel().select(item, currentWindow: second)
                        }
                        let workspace = try XCTUnwrap(second.workspaceManager.activeWorkspace)
                        XCTAssertTrue(workspace.composeTabs.contains { $0.id == tabID }, "The chat's tab opened \(label).")
                        XCTAssertEqual(workspace.stashedTabs, [], "The chat left the archive \(label).")
                        XCTAssertEqual(second.promptManager.activeComposeTabID, tabID, label)
                        let reopened = await viewModel.ensureSessionReady(tabID: tabID)
                        XCTAssertTrue(reopened.hasCurrentRestorationFailure, label)
                    }
                    XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), Self.unreadableFileBytes, label)
                }
            }
        }

        /// A tab without an agent session is in the switcher's "All Agents" while Context Builder works in it, also
        /// when its last activity is old. It reads as running while the work goes on, whatever its attention is.
        func testSwitcherListsATabWithoutAnAgentSessionWhileContextBuilderWorksInIt() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let manager = fixture.window.workspaceManager
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspace.id })
                var working = ComposeTabState(name: "Context Builder run")
                working.lastModified = Date(timeIntervalSince1970: 0)
                manager.workspaces[index].composeTabs.append(working)
                fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                    manager.workspaces[index].composeTabs,
                    activeComposeTabID: fixture.tabID
                )
                let started = Date()
                manager.tabActivity.setBuilder(
                    .init(claimID: UUID(), startedAt: started, answerStartedAt: nil, canStop: true),
                    workspaceID: fixture.workspace.id,
                    tabID: working.id
                )
                let items = AgentNavigationHUDSnapshotBuilder.allAgentsSnapshot(windows: [fixture.window]).items
                let item = try XCTUnwrap(items.first { $0.tabID == working.id }, "The switcher leaves out the working tab")
                XCTAssertEqual(item.activitySignal, .builder(since: started))
                XCTAssertEqual(item.runState, .running)

                manager.recordTabActivityFailure(
                    .oracle,
                    in: WorkspaceSelectionIdentity(workspaceID: fixture.workspace.id, tabID: working.id),
                    id: UUID(),
                    message: "An earlier question failed",
                    chatID: nil
                )
                let withFailure = AgentNavigationHUDSnapshotBuilder.allAgentsSnapshot(windows: [fixture.window]).items
                let failedItem = try XCTUnwrap(withFailure.first { $0.tabID == working.id })
                XCTAssertEqual(failedItem.attentionState, .failed)
                XCTAssertEqual(failedItem.statusLabel, "Running", "A working tab reads as its attention")
            }
        }

        // MARK: - Archiving a tab without a chat

        /// The first tab of a workspace has no chat until something is sent, so nothing in the tab is saved.
        /// Cmd-W gives the message a chat. The text was typed before the session existed, and the editor stores
        /// it once more after the tab is gone. It must come back once, in the same window and in one that reads
        /// the chats' files again.
        func testArchivedUnlinkedDraftRestoresItsWholeMessageOnce() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                fixture.gate.open()
                let window = fixture.window
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                addOtherTab(to: fixture)
                let text = "  Check the diff\n\nThen the tests \n"
                viewModel.storeEditorDraftText(for: tabID, text)
                let imageURL = fixture.rootURL.appendingPathComponent("draft.png")
                try Data("draft".utf8).write(to: imageURL)
                viewModel.attachImages(tabID: tabID, urls: [imageURL])
                viewModel.addPendingTaggedFile(tabID: tabID, relativePath: "Sources/Tagged.swift")
                viewModel.selectWorkflow(AgentWorkflow.review.definition)
                let message = try XCTUnwrap(viewModel.sessions[tabID]?.unsentMessage)
                defer {
                    for case let .localFile(path) in message.images.map(\.source) {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                }
                XCTAssertEqual(message.text, text, "Precondition: the session took over the text.")
                XCTAssertEqual(message.images.count, 1, "Precondition: the image is attached.")

                var warnings: [String] = []
                window.test_warningObserver = { warnings.append($1) }
                var hasFinished = false
                window.test_stashDidFinish = { hasFinished = true }
                window.closeActiveComposeTabFromShortcut()
                try await waitUntil("Cmd-W has finished") { hasFinished }
                XCTAssertEqual(warnings, [])
                viewModel.storeEditorDraftText(for: tabID, text)

                let archived = try XCTUnwrap(window.workspaceManager.activeWorkspace?.stashedTabs.first { $0.tab.id == tabID })
                let chatID = try XCTUnwrap(archived.tab.activeAgentSessionID, "The archived tab has no chat, so its message is lost.")
                await AgentSavedChats.shared.waitForAllWrites()
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: chatID, for: fixture.workspace)
                XCTAssertEqual(saved?.unsentMessage, message)
                XCTAssertEqual(saved?.transcript?.turns.count ?? 0, 0, "Nothing was sent.")

                @MainActor func assertRestores(in window: WindowState, _ moment: String) async throws {
                    let model = window.agentModeViewModel
                    let archivedTabs = try XCTUnwrap(window.workspaceManager.activeWorkspace).stashedTabs
                    let rows = model.filteredArchivedSessionTabs(archivedTabs)
                    XCTAssertEqual(rows.map(\.tab.id), [tabID], moment)
                    try await window.promptManager.unstashTab(XCTUnwrap(rows.first, moment).id)
                    let reopened = await model.ensureSessionReady(tabID: tabID)
                    XCTAssertEqual(reopened.activeAgentSessionID, chatID, moment)
                    assertMessageBox(of: reopened, in: model, holds: message, moment)
                    XCTAssertEqual(window.workspaceManager.activeWorkspace?.stashedTabs, [], "The row is gone \(moment).")
                }
                try await withWindowAfterIndexRebuild(fixture) { second in
                    try await assertRestores(in: second, "from the file")
                }
                try await assertRestores(in: window, "in the same window")
            }
        }

        /// A chosen workflow alone is no message. Archiving the tab still leaves its blank text behind, and the
        /// tab must not get a chat for that when it's archived again before it has a session.
        func testUnusedTabGetsNoChatWhenItIsArchivedAgain() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                addOtherTab(to: fixture)
                viewModel.selectWorkflow(AgentWorkflow.review.definition)
                XCTAssertNotNil(viewModel.sessions[tabID]?.selectedWorkflow, "Precondition: the tab has a workflow.")
                for step in ["the first time", "again"] {
                    let archived = await fixture.prompt.stashTab(tabID)
                    XCTAssertEqual(archived.removedComposeTabIDs, [tabID], step)
                    let stashed = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.first, step)
                    XCTAssertNil(stashed.tab.activeAgentSessionID, "Archived \(step).")
                    XCTAssertFalse(viewModel.shouldShowArchivedSession(for: stashed), "Archived \(step).")
                    if step == "the first time" {
                        XCTAssertEqual(viewModel.tabDraftText[tabID], "", "Precondition: the archive left blank text.")
                    }
                    _ = await fixture.prompt.restoreStashedComposeTab(containingTabID: tabID)
                    XCTAssertNil(viewModel.sessions[tabID], "Precondition: the restored tab has no session.")
                }
            }
        }

        /// The archive of two tabs without a chat can't keep a message: its save fails, its text or its tab's
        /// link changes during the save, or the empty tab gets text meanwhile. Both tabs stay open with what they
        /// hold, and archiving them again keeps it in the chat that the first try made.
        func testUnlinkedDraftStaysOpenWhenItsArchiveCannotSaveIt() async throws {
            enum Trouble: CaseIterable { case saveFails, textChanges, linkIsLost, emptyTabGetsText }
            for trouble in Trouble.allCases {
                let label = "\(trouble)"
                try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                    fixture.gate.open()
                    let viewModel = fixture.viewModel
                    let manager = fixture.window.workspaceManager
                    let tabID = fixture.tabID
                    viewModel.setAgentModeActive(true)
                    await viewModel.test_waitForSessionListCacheRefresh()
                    let otherTabID = try XCTUnwrap(addOtherTab(to: fixture))
                    addOtherTab(to: fixture)
                    let openTabIDs = manager.activeWorkspace?.composeTabs.map(\.id)
                    viewModel.storeEditorDraftText(for: tabID, "Typed")
                    var saves = 0
                    viewModel.test_setAgentSessionSaver { [weak viewModel] chat, workspace, itemCount in
                        saves += 1
                        if saves == 1 {
                            switch trouble {
                            case .saveFails: throw CocoaError(.fileWriteOutOfSpace)
                            case .textChanges: viewModel?.storeEditorDraftText(for: tabID, "Typed and changed")
                            case .linkIsLost:
                                XCTAssertTrue(manager.compareAndSetActiveAgentSessionID(
                                    expected: chat.id, replacement: nil, forTabID: tabID, inWorkspaceID: workspace.id
                                ), "Precondition: the tab had the link.")
                            case .emptyTabGetsText: viewModel?.storeEditorDraftText(for: otherTabID, "Typed meanwhile")
                            }
                        }
                        return try await AgentSessionDataService.shared.saveAgentSession(
                            chat, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: itemCount
                        )
                    }
                    let texts = [
                        tabID: trouble == .textChanges ? "Typed and changed" : "Typed",
                        otherTabID: trouble == .emptyTabGetsText ? "Typed meanwhile" : ""
                    ]

                    let refused = await fixture.prompt.stashComposeTabs(withIDs: [tabID, otherTabID])

                    XCTAssertEqual(refused.rejections.count, 1, label)
                    // The save itself refuses the first two. The other two pass it, and only the check for a message
                    // without a link is left.
                    if trouble == .linkIsLost || trouble == .emptyTabGetsText {
                        XCTAssertEqual(refused.rejections.map(\.message), [Self.draftNotArchivedMessage], label)
                    }
                    XCTAssertEqual(refused.removedComposeTabIDs, [], label)
                    XCTAssertEqual(manager.activeWorkspace?.composeTabs.map(\.id), openTabIDs, label)
                    XCTAssertEqual(manager.activeWorkspace?.stashedTabs, [], label)
                    for (id, text) in texts {
                        XCTAssertEqual(viewModel.retrieveDraftText(for: id), text, label)
                    }
                    if trouble != .linkIsLost {
                        XCTAssertTrue(viewModel.activeTranscriptPresentation.bindingsHydrated, "The open tab shows its new chat (\(label)).")
                    }
                    let chatID = try XCTUnwrap(viewModel.sessions[tabID]?.activeAgentSessionID, label)

                    let archived = await fixture.prompt.stashComposeTabs(withIDs: [tabID, otherTabID])

                    XCTAssertEqual(archived.rejections, [], label)
                    XCTAssertEqual(archived.removedComposeTabIDs, [tabID, otherTabID], label)
                    await AgentSavedChats.shared.waitForAllWrites()
                    let archivedTabs = try XCTUnwrap(manager.activeWorkspace).stashedTabs
                    let links = Dictionary(uniqueKeysWithValues: archivedTabs.map { ($0.tab.id, $0.tab.activeAgentSessionID) })
                    XCTAssertEqual(links[tabID], chatID, "The second try used another chat (\(label)).")
                    let listed = viewModel.filteredArchivedSessionTabs(archivedTabs).map(\.tab.id)
                    XCTAssertEqual(Set(listed), Set(texts.filter { !$0.value.isEmpty }.keys), label)
                    for id in listed {
                        let listedChatID = try XCTUnwrap(links[id] ?? nil, label)
                        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: listedChatID, for: fixture.workspace)
                        XCTAssertEqual(saved?.unsentMessage?.text, texts[id], label)
                    }
                }
            }
        }

        /// The sidebar can show an earlier chat for a tab without one, because that chat's file names the tab.
        /// If the tab got a new chat for its text, no list would show the earlier chat any more. So archiving
        /// the row is refused, with the reason, until the text is sent or cleared. So is Cmd-W while the
        /// sidebar's list loads, because the earlier chat can still be missing from it.
        func testArchivingADraftNeverHidesAnEarlierChatOfItsTab() async throws {
            try await withSavedTabFixture(selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                addOtherTab(to: fixture)
                viewModel.storeEditorDraftText(for: tabID, "Typed")
                viewModel.sessionIndexStore.setSessionListCacheReadyDirectly(false)
                let early = await fixture.prompt.stashTab(tabID)
                XCTAssertEqual(early.rejections.map(\.message), [Self.draftNotArchivedMessage])
                XCTAssertEqual(early.removedComposeTabIDs, [])

                indexSavedChat(fixture.sessionID, tabID: tabID, name: "Saved", in: viewModel)
                viewModel.sessionIndexStore.setSessionListCacheReadyDirectly(true)
                @MainActor func archiveRow() async throws {
                    let row = try XCTUnwrap(viewModel.agentChatsSidebarSessions(for: fixture.prompt.currentComposeTabs).first { $0.tabID == tabID })
                    XCTAssertEqual(row.sessionID, fixture.sessionID, "The row must keep showing the earlier chat.")
                    XCTAssertTrue(row.canStash, "Precondition: the row offers Archive.")
                    await viewModel.performSidebarBulkAction(
                        .stash,
                        origin: .command,
                        commandProgressPlacement: .row,
                        targets: .init(
                            workspaceID: fixture.workspace.id,
                            activeDeleteTabIDs: [],
                            archivedDeleteTargets: [],
                            stashTabIDs: [tabID],
                            pinTabIDs: [],
                            unpinTabIDs: [],
                            sessionIDs: [.active(tabID: tabID): row.sessionID]
                        ),
                        promptManager: fixture.prompt
                    )
                }

                try await archiveRow()

                XCTAssertEqual(
                    viewModel.ui.sessionSidebar.selectionState.notice?.message,
                    "The sidebar shows an earlier chat for this tab, and the unsent message can't be archived with it. Send or clear the message first."
                )
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.stashedTabs, [])
                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), "Typed")

                viewModel.storeEditorDraftText(for: tabID, "")
                try await archiveRow()

                XCTAssertNil(viewModel.ui.sessionSidebar.selectionState.notice)
                let archivedTabs = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace).stashedTabs
                let listed = viewModel.filteredArchivedSessionTabs(archivedTabs)
                XCTAssertEqual(listed.map { viewModel.archivedSessionID(for: $0) }, [fixture.sessionID])
            }
        }

        // MARK: - Unsent messages

        /// Archiving drops the tab's session, so an unsent message comes back only from the chat's
        /// file. The editor stores its text again when it leaves the archived tab, which must not
        /// double it. An image whose copy is gone by then is left out, and cleared text stays cleared.
        func testArchivedChatComesBackWithItsUnsentMessageOnce() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let held = try await loadSavedChat(fixture)

                let text = "Not sent yet"
                let taggedPath = "Sources/Tagged.swift"
                let imageURLs = ["kept.png", "cleaned.png"].map { fixture.rootURL.appendingPathComponent($0) }
                for url in imageURLs {
                    try Data(url.lastPathComponent.utf8).write(to: url)
                }
                viewModel.storeEditorDraftText(for: tabID, text)
                viewModel.attachImages(tabID: tabID, urls: imageURLs)
                viewModel.addPendingTaggedFile(tabID: tabID, relativePath: taggedPath)
                viewModel.selectWorkflow(AgentWorkflow.review.definition)
                let images = held.session.pendingImageAttachments
                let copies = images.compactMap { image -> String? in
                    guard case let .localFile(path) = image.source else { return nil }
                    return path
                }
                defer { copies.forEach { try? FileManager.default.removeItem(atPath: $0) } }
                XCTAssertEqual(copies.count, 2, "Precondition: both images are attached.")

                let archived = await fixture.prompt.stashTab(tabID)
                XCTAssertEqual(archived.removedComposeTabIDs, [tabID], "Precondition: the chat was archived.")
                viewModel.storeEditorDraftText(for: tabID, text)
                try FileManager.default.removeItem(atPath: copies[1])

                let reopened = try await reopenArchivedTab(fixture)
                XCTAssertFalse(reopened === held.session, "Precondition: the tab got a new session.")
                XCTAssertEqual(viewModel.mergeDraftForEditor(tabID: tabID, editorText: text), text)
                XCTAssertEqual(reopened.pendingImageAttachments.map(\.id), [images[0].id])
                XCTAssertEqual(reopened.pendingTaggedFileAttachments.map(\.relativePath), [taggedPath])
                XCTAssertEqual(reopened.selectedWorkflow?.id, AgentWorkflow.review.definition.id)
                XCTAssertEqual(reopened.items.map(\.id), [fixture.savedRowID], "Nothing was sent.")
                XCTAssertFalse(reopened.isDirty, "Opening the chat doesn't change it.")

                viewModel.storeEditorDraftText(for: tabID, "")
                _ = await fixture.prompt.stashTab(tabID)
                let reopenedAgain = try await reopenArchivedTab(fixture)
                XCTAssertEqual(reopenedAgain.draftText, "")
                XCTAssertEqual(reopenedAgain.pendingImageAttachments.map(\.id), [images[0].id])
            }
        }

        /// Text typed while the chat still loads goes below the message its file holds, also when it starts
        /// like that message. Archiving at that moment waits for the load, so both reach the file.
        func testDraftTypedDuringALoadJoinsTheSavedOne() async throws {
            for typed in ["Typed meanwhile", "Saved drafts are new text"] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let tabID = fixture.tabID
                    _ = try await loadSavedChat(fixture)
                    viewModel.storeEditorDraftText(for: tabID, "Saved draft")
                    _ = await fixture.prompt.stashTab(tabID)

                    fixture.gate.close()
                    _ = await fixture.prompt.restoreStashedComposeTab(containingTabID: tabID)
                    try await waitUntil("the second load reaches preparation") { fixture.gate.entryCount == 2 }
                    viewModel.storeEditorDraftText(for: tabID, typed)
                    var archiveHasFinished = false
                    let archive = Task {
                        defer { archiveHasFinished = true }
                        return await fixture.prompt.stashTab(tabID)
                    }
                    // Gives archiving time to finish, which it must not do while the load is held.
                    for _ in 0 ..< 200 {
                        await Task.yield()
                    }
                    XCTAssertFalse(archiveHasFinished, "Archiving didn't wait for the load.")
                    fixture.gate.open()
                    let report = await archive.value
                    XCTAssertEqual(report.removedComposeTabIDs, [tabID])

                    let reopened = try await reopenArchivedTab(fixture)
                    XCTAssertEqual(reopened.draftText, "Saved draft\n" + typed)
                }
            }
        }

        /// A follow-up that Stop gave back is only in the composer. Closing the window writes it to
        /// the chat's file, and the next window shows it without sending it. The text keeps its last
        /// line break.
        func testClosingTheWindowKeepsAMessageGivenBackToTheComposer() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let held = try await loadSavedChat(fixture)
                let text = "Returned follow-up\n"
                let taggedFile = AgentTaggedFileAttachment(relativePath: "Sources/Tagged.swift", displayName: "Tagged.swift")
                fixture.viewModel.restoreRejectedManualSubmissionComposerState(
                    tabID: fixture.tabID,
                    session: held.session,
                    draftText: text,
                    images: [],
                    taggedFiles: [taggedFile],
                    selectedWorkflow: nil,
                    selectedWorkflowMutationGeneration: nil,
                    message: ""
                )

                try await closeWindow(fixture)

                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let reopened = await model.ensureSessionReady(tabID: fixture.tabID)
                    XCTAssertEqual(reopened.draftText, text)
                    XCTAssertEqual(reopened.pendingTaggedFileAttachments.map(\.relativePath), [taggedFile.relativePath])
                    XCTAssertEqual(reopened.items.map(\.id), [fixture.savedRowID], "Nothing was sent.")
                }
            }
        }

        /// Archiving, a workspace switch and a window close end the run or the start that was to deliver
        /// the follow-ups. The chat's file then has their text and files in its message box, above what
        /// was typed since, and no row that looks sent. The editor can leave the tab after the drop and
        /// store its text again, which must not double it.
        func testDroppingAChatSavesItsWaitingFollowUpsAsUnsent() async throws {
            enum Drop: CaseIterable {
                case archive, workspaceSwitch, windowClose
            }
            for (drop, startIsPending) in Drop.allCases.flatMap({ [($0, false), ($0, true)] }) {
                let label = "\(drop), \(startIsPending ? "the first one's start is pending" : "a run is active")"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let tabID = fixture.tabID
                    viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                    let session = try await loadSavedChat(fixture).session
                    let sent = send("Sent message", in: session)
                    session.runState = .waitingForApproval
                    let image = AgentImageAttachment(source: .url("https://example.invalid/queued.png"))
                    let file = AgentTaggedFileAttachment(relativePath: "Sources/Tagged.swift", displayName: "Tagged.swift")
                    session.pendingImageAttachments = [image]
                    session.pendingTaggedFileAttachments = [file]
                    for text in ["First follow-up", "Second follow-up"] {
                        XCTAssertEqual(viewModel.submitUserTurn(text: text, tabID: tabID), .submitted, label)
                    }
                    XCTAssertEqual(session.pendingInstructions.count, 2, "\(label): precondition, both wait")
                    viewModel.storeEditorDraftText(for: tabID, "Typed since")
                    let preparation = StartupTestHeldGate()
                    defer { preparation.release() }
                    if startIsPending {
                        session.runState = .completed
                        viewModel.test_beforeStartMessageAugmentation = { _ in await preparation.wait() }
                        let first = session.pendingInstructions.removeFirst()
                        Task { await viewModel.test_startFollowUpRun(for: session, instruction: first) }
                        try await waitUntil("\(label): the start prepares its message") { preparation.isWaiting }
                    }

                    @MainActor func assertUnsent(
                        _ reopened: AgentModeViewModel.TabSession,
                        in model: AgentModeViewModel,
                        editorText: String?
                    ) throws {
                        XCTAssertFalse(reopened === session, "\(label): precondition, the chat was loaded again")
                        XCTAssertEqual(reopened.items.filter { $0.kind == .user }.map(\.id), [fixture.savedRowID, sent], label)
                        let unsent = try XCTUnwrap(savedChat(fixture).unsentMessage, label)
                        XCTAssertEqual(unsent.text, "First follow-up\nSecond follow-up\nTyped since", label)
                        XCTAssertEqual(unsent.images.map(\.id), [image.id], label)
                        XCTAssertEqual(unsent.taggedFiles.map(\.relativePath), [file.relativePath], label)
                        XCTAssertEqual(reopened.draftText, unsent.text, label)
                        // The editor shows what it held for the tab until the chat has loaded.
                        XCTAssertEqual(model.mergeDraftForEditor(tabID: tabID, editorText: editorText), unsent.text, label)
                    }
                    switch drop {
                    case .archive:
                        let archived = await fixture.prompt.stashTab(tabID)
                        XCTAssertEqual(archived.removedComposeTabIDs, [tabID], "\(label): precondition, it was archived")
                        viewModel.storeEditorDraftText(for: tabID, "Typed since")
                        try await assertUnsent(reopenArchivedTab(fixture), in: viewModel, editorText: "Typed since")
                    case .workspaceSwitch:
                        _ = try await switchToAnotherWorkspace(fixture)
                        viewModel.storeEditorDraftText(for: tabID, "Typed since")
                        try await switchWorkspace(of: fixture, to: fixture.workspace.id)
                        // The way back clears what the app kept for the editor, so it starts empty.
                        try await assertUnsent(viewModel.ensureSessionReady(tabID: tabID), in: viewModel, editorText: "")
                    case .windowClose:
                        try await closeWindow(fixture)
                        await withSecondWindow(fixture) { second in
                            let model = second.agentModeViewModel
                            try await assertUnsent(model.ensureSessionReady(tabID: tabID), in: model, editorText: nil)
                        }
                    }
                }
            }
        }

        /// A workspace switch drops the session with its unsent message. The editor stores its text
        /// again when it leaves the tab, after the switch, which must not double the text. Without that,
        /// text typed while the chat was still loading comes back too.
        func testSwitchingWorkspacesAndBackKeepsTheUnsentMessage() async throws {
            for (label, isSaved, isLoading) in [("just typed", false, false), ("saved before", true, false), ("still loading", false, true)] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let tabID = fixture.tabID
                    if isLoading {
                        _ = try await activateSelectedTabAndHoldPreparation(fixture)
                    } else {
                        _ = try await loadSavedChat(fixture)
                    }
                    viewModel.storeEditorDraftText(for: tabID, "Not sent yet")
                    if isSaved {
                        await viewModel.flushSave(for: tabID)
                        XCTAssertEqual(try savedChat(fixture).unsentMessage?.text, "Not sent yet", "Precondition: the text is saved.")
                    }
                    _ = try await switchToAnotherWorkspace(fixture, openingTheGate: true)
                    if !isLoading {
                        viewModel.storeEditorDraftText(for: tabID, "Not sent yet")
                    }
                    try await switchWorkspace(of: fixture, to: fixture.workspace.id)

                    let reopened = await viewModel.ensureSessionReady(tabID: tabID)
                    XCTAssertEqual(reopened.draftText, "Not sent yet", label)
                    XCTAssertEqual(reopened.items.map(\.id), [fixture.savedRowID], "Nothing was sent: \(label).")
                }
            }
        }

        /// A chat's load failed, and Retry is running. A file tagged meanwhile reaches the chat's file, also
        /// when the switch or the close comes before Retry has finished.
        func testDroppingAChatDuringARetryKeepsWhatWasAddedMeanwhile() async throws {
            for closes in [false, true] {
                try await withSavedTabFixture(savedFile: .unreadable, selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let held = try await activateSelectedTabAndFailLoad(fixture)
                    try fixture.savedFileBytes.write(to: fixture.savedFileURL)
                    fixture.gate.close()
                    viewModel.retryTranscriptRestoration(tabID: fixture.tabID)
                    try await waitUntil("Retry's load reaches preparation") { fixture.gate.entryCount == 2 }
                    XCTAssertTrue(held.session.hasCurrentRestorationFailure, "Precondition: Retry hasn't loaded the chat yet.")
                    viewModel.addPendingTaggedFile(tabID: fixture.tabID, relativePath: "Sources/Tagged.swift")

                    if closes {
                        let close = Task { try await closeWindow(fixture) }
                        // Gives the close time to finish, which it must not do while Retry is held.
                        try await Task.sleep(nanoseconds: 100_000_000)
                        fixture.gate.open()
                        try await close.value
                    } else {
                        _ = try await switchToAnotherWorkspace(fixture, openingTheGate: true)
                    }

                    await AgentSavedChats.shared.waitForAllWrites()
                    let saved = try savedChat(fixture)
                    XCTAssertEqual(saved.unsentMessage?.taggedFiles.map(\.relativePath), ["Sources/Tagged.swift"], "closes: \(closes)")
                    XCTAssertEqual(try userMessages(in: saved), [fixture.savedRowID], "closes: \(closes)")
                }
            }
        }

        /// A switch still waits for a chat's load when the next switch has finished. It must not drop the
        /// sessions of the workspace that is open now.
        func testAnOlderWorkspaceSwitchLeavesTheOpenWorkspaceAlone() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let manager = fixture.window.workspaceManager
                let held = try await activateSelectedTabAndHoldPreparation(fixture)
                viewModel.storeEditorDraftText(for: fixture.tabID, "Not sent yet")
                let second = manager.createWorkspace(name: "Second", repoPaths: fixture.workspace.repoPaths, ephemeral: true)
                await manager.switchWorkspace(to: second, saveState: false, reason: "agentTranscriptRestorationBindingTests")
                try await Task.sleep(nanoseconds: 50_000_000)
                XCTAssertTrue(viewModel.hasPendingWorkspaceSwitchDiscard, "Precondition: the first switch waits for the load.")

                // Without its chat, the tab doesn't hold up the next switch.
                _ = viewModel.test_installPersistentSessionBinding(sessionID: nil, on: held.session)
                _ = try await switchToAnotherWorkspace(fixture)
                let open = viewModel.session(for: UUID())
                fixture.gate.open()
                await held.producer.value
                try await Task.sleep(nanoseconds: 50_000_000)

                XCTAssertTrue(viewModel.sessions[open.tabID] === open)
            }
        }

        /// Send waits until the chat has loaded. The text stays in the message box.
        func testSendWaitsUntilTheChatHasLoaded() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                // The first load also waits for the fixture's workspace switch, which blocks Send by itself.
                _ = try await loadSavedChat(fixture)
                _ = await fixture.prompt.stashTab(tabID)
                fixture.gate.close()
                _ = await fixture.prompt.restoreStashedComposeTab(containingTabID: tabID)
                try await waitUntil("the second load reaches preparation") { fixture.gate.entryCount == 2 }
                viewModel.storeEditorDraftText(for: tabID, "Typed")
                XCTAssertNil(viewModel.makeComposerSubmitTarget(tabID: tabID, session: viewModel.sessions[tabID]))
                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), "Typed")

                fixture.gate.open()
                try await waitUntil("Send works again") { viewModel.ui.composer.props.submitTarget?.tabID == tabID }
                XCTAssertEqual(viewModel.sessions[tabID]?.isSavedChatLoaded, true)
                XCTAssertEqual(viewModel.retrieveDraftText(for: tabID), "Typed")
            }
        }

        /// A save that is still running when the switch drops the session can hold an older composer.
        /// Text that was cleared before that save and typed again during it must not be lost, although
        /// it equals the text that the file held before the save.
        func testSwitchingDuringASaveKeepsTextThatWasClearedAndTypedAgain() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let writes = PreparationGate()
                defer { writes.open() }
                let held = try await loadSavedChat(fixture)
                viewModel.storeEditorDraftText(for: tabID, "Not sent yet")
                await viewModel.flushSave(for: tabID)
                XCTAssertEqual(try savedChat(fixture).unsentMessage?.text, "Not sent yet", "Precondition: the file holds the text.")

                holdSaves(of: viewModel, at: writes)
                viewModel.storeEditorDraftText(for: tabID, "")
                let runningSave = Task { await viewModel.flushSave(for: tabID) }
                defer { runningSave.cancel() }
                try await waitUntil("the save without the text is writing") { writes.entryCount == 1 }
                viewModel.storeEditorDraftText(for: tabID, "Not sent yet")
                // The approval store can mark the chat as changed late, and that alone would save it.
                held.session.isDirty = false

                _ = try await switchToAnotherWorkspace(fixture)
                XCTAssertEqual(writes.entryCount, 1, "The copy didn't wait for the running save.")
                writes.open()
                await runningSave.value
                try await switchWorkspace(of: fixture, to: fixture.workspace.id)

                let reopened = await viewModel.ensureSessionReady(tabID: tabID)
                XCTAssertEqual(reopened.draftText, "Not sent yet")
            }
        }

        /// A link can open another chat in the tab. The unsent message stays with the chat it was typed
        /// in. The editor still holds it at that moment, and must not store it in the linked chat.
        func testLinkToAnotherChatInTheTabLeavesTheUnsentMessageWithItsOwnChat() async throws {
            for linkedText in ["", "Typed in the linked chat"] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let viewModel = fixture.viewModel
                    let tabID = fixture.tabID
                    let text = "Typed in the first chat"
                    _ = try await loadSavedChat(fixture)
                    viewModel.storeEditorDraftText(for: tabID, text)
                    viewModel.selectWorkflow(AgentWorkflow.review.definition)
                    var linkedChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: tabID, name: "Linked")
                        .withItems([.user("Sent in the linked chat")])
                    if !linkedText.isEmpty {
                        linkedChat.unsentMessage = AgentUnsentMessage(text: linkedText, images: [], taggedFiles: [], workflowID: nil)
                    }
                    let linkedURL = try await AgentSessionDataService.shared.saveAgentSession(linkedChat, for: fixture.workspace)

                    let result = await viewModel.activateRoutedAgentSession(tabID: tabID, sessionID: linkedChat.id, workspace: fixture.workspace)

                    XCTAssertEqual(result, .ready)
                    XCTAssertEqual(viewModel.draftRestorationEvent?.tabID, tabID, "The editor on screen isn't told.")
                    viewModel.storeEditorDraftText(for: tabID, text)
                    XCTAssertEqual(viewModel.mergeDraftForEditor(tabID: tabID, editorText: text), linkedText)
                    let linked = try XCTUnwrap(viewModel.sessions[tabID])
                    XCTAssertNil(linked.selectedWorkflow)
                    linked.isDirty = true
                    try await closeWindow(fixture)

                    let first = try savedChat(fixture).unsentMessage
                    XCTAssertEqual(first?.text, text)
                    XCTAssertEqual(first?.workflowID, AgentWorkflow.review.definition.id)
                    let second = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: linkedURL))
                    XCTAssertEqual(second.unsentMessage?.text ?? "", linkedText)
                    XCTAssertNil(second.unsentMessage?.workflowID)
                }
            }
        }

        /// Links can open another chat in the tab and then the first one again. The sidebar row follows
        /// each time, because Rename and Delete act on the chat the row holds.
        func testSidebarRowFollowsLinksToAnotherChatInTheTabAndBack() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                _ = try await loadSavedChat(fixture)
                let linkedChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Linked")
                _ = try await AgentSessionDataService.shared.saveAgentSession(linkedChat, for: fixture.workspace)

                for (step, sessionID) in [("another chat", linkedChat.id), ("the first chat again", fixture.sessionID)] {
                    let result = await viewModel.activateRoutedAgentSession(tabID: fixture.tabID, sessionID: sessionID, workspace: fixture.workspace)
                    XCTAssertEqual(result, .ready, "Precondition: the link opened \(step).")
                    let row = viewModel.agentChatsSidebarSessions(for: fixture.prompt.currentComposeTabs).first
                    XCTAssertEqual(row?.sessionID, sessionID, "The row must hold \(step)")
                }
            }
        }

        /// Closing a window waits for a chat that is still loading, so the text typed meanwhile
        /// reaches its file.
        func testClosingTheWindowDuringALoadKeepsTheTypedText() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                _ = try await activateSelectedTabAndHoldPreparation(fixture)
                fixture.viewModel.storeEditorDraftText(for: fixture.tabID, "Typed during the load")
                fixture.gate.open()

                try await closeWindow(fixture)

                let onDisk = try savedChat(fixture)
                XCTAssertEqual(onDisk.unsentMessage?.text, "Typed during the load")
                XCTAssertEqual(try userMessages(in: onDisk), [fixture.savedRowID])
            }
        }

        // MARK: - First message with New worktree

        /// The user closes the window while the new chat's tab opens. Only the tab where the message was
        /// typed has it then, and that tab has no chat. The user has replaced the text there meanwhile, and
        /// the new one happens to start with the same letters. Both must be kept.
        func testInterruptedFirstWorktreeSendKeepsTheDraftDuringActivation() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                viewModel.storeEditorDraftText(for: fixture.tabID, " yes\n")
                let opening = PreparationGate()
                defer { opening.open() }
                let send = try beginFirstWorktreeSend(in: fixture) {
                    let newTabID = await viewModel.createAndActivateSessionTab()
                    await opening.enterAndWait()
                    return newTabID
                }
                await fulfillment(of: [opening.firstEntry], timeout: Self.waitTimeout)
                viewModel.storeEditorDraftText(for: fixture.tabID, "yesterday's plan")
                let message = AgentUnsentMessage(text: " yes\n\nyesterday's plan", images: [], taggedFiles: [], workflowID: nil)

                fixture.window.beginClose()
                opening.open()
                let result = await send.value

                XCTAssertFalse(result.isAcceptedSubmission)
                XCTAssertNotNil(
                    fixture.window.workspaceManager.activeAgentSessionID(forTabID: fixture.tabID, inWorkspaceID: fixture.workspace.id),
                    "The tab needs a chat before the close cancels the running work."
                )
                XCTAssertEqual(viewModel.sessions[fixture.tabID]?.unsentMessage, message)
                await fixture.window.tearDown()
                try await assertTab(fixture.tabID, of: fixture, reopensWith: message)
            }
        }

        /// The user confirms a switch while the app prepares the worktree. The message must be back in its tab
        /// before the switch goes on and cancels the running work. The other workspace has a tab with the same
        /// ID, whose chat must stay as it is.
        func testInterruptedFirstWorktreeSendKeepsTheOriginalMessageWhenSwitchingWorkspaces() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let preparing = PreparationGate()
                defer { preparing.open() }
                let held = try await beginFirstWorktreeSendWithAttachments(
                    in: fixture,
                    draftText: "  Check the diff\n\nThen the tests \n",
                    holdingAt: preparing
                )
                let source = viewModel.session(for: tabID)

                let target = try await makeOtherWorkspace(fixture, withSameTabID: true)
                let declined = try await requestSwitch(of: fixture, to: target, allow: false)
                XCTAssertFalse(declined.didSwitch)
                XCTAssertTrue(source.isComposerSubmissionInFlight, "Declining must leave the send alone.")
                XCTAssertNil(source.activeAgentSessionID, "Declining must leave the send alone.")
                let switched = try await requestSwitch(of: fixture, to: target, allow: true) {
                    XCTAssertNotNil(
                        fixture.window.workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: fixture.workspace.id),
                        "The tab needs a chat before the switch cancels the running work."
                    )
                    XCTAssertFalse(source.isComposerSubmissionInFlight, "The send must end before the switch goes on.")
                }
                XCTAssertTrue(switched.didSwitch, "Precondition: the window switched. \(switched.message ?? "")")
                try await waitUntil("Agent Mode drops the sessions") { !viewModel.hasPendingWorkspaceSwitchDiscard }
                preparing.open()
                let result = await held.send.value

                XCTAssertFalse(result.isAcceptedSubmission)
                let shown = await viewModel.ensureSessionReady(tabID: tabID)
                XCTAssertEqual(shown.items.map(\.text), [Self.otherChatText], "The other workspace shows its own chat.")
                XCTAssertNil(shown.unsentMessage, "The message must not turn up in the other workspace.")
                try await assertTab(tabID, of: fixture, reopensWith: held.message)
                try await assertTab(held.newTabID, of: fixture, reopensWith: nil, "the new chat")
            }
        }

        /// The user closes the window while the app prepares the worktree. The new chat's tab has copies of
        /// the attachments then. It keeps what the user adds there, also a workflow chosen again.
        func testInterruptedFirstWorktreeSendKeepsTheOriginalMessageWhenClosingTheWindow() async throws {
            try await withSavedTabFixture(savedFile: .missing, selectsTab: true, linksTab: false) { fixture in
                let viewModel = fixture.viewModel
                let preparing = PreparationGate()
                defer { preparing.open() }
                let held = try await beginFirstWorktreeSendWithAttachments(in: fixture, draftText: nil, holdingAt: preparing)

                viewModel.storeEditorDraftText(for: held.newTabID, "Typed in the new chat")
                viewModel.addPendingTaggedFile(tabID: held.newTabID, relativePath: "Package.swift")
                viewModel.selectWorkflow(AgentWorkflow.review.definition)
                let addedInNewTab = AgentUnsentMessage(
                    text: "Typed in the new chat",
                    images: [],
                    taggedFiles: viewModel.session(for: held.newTabID).pendingTaggedFileAttachments
                        .filter { $0.relativePath == "Package.swift" },
                    workflowID: AgentWorkflow.review.definition.id
                )
                fixture.window.beginClose()
                preparing.open()
                let result = await held.send.value

                XCTAssertFalse(result.isAcceptedSubmission)
                await fixture.window.tearDown()
                try await assertTab(fixture.tabID, of: fixture, reopensWith: held.message)
                try await assertTab(held.newTabID, of: fixture, reopensWith: addedInNewTab, "the new chat")
            }
        }

        // MARK: - Leaving a chat that isn't saved yet

        /// A message sent just before a workspace switch is still waiting for its delayed save when
        /// the switch drops the session. The chat's file must hold it once, with the run cancelled,
        /// and the chat must not turn up in the workspace that is opened. That one can have a tab
        /// with the same ID, like a copy of a workspace, and the tab shows its own chat there.
        /// Reply text that was still buffered is in the file, too. Codex has its own buffer handling.
        func testSwitchingWorkspacesSavesAMessageSentJustBefore() async throws {
            for targetHasSameTabID in [false, true] {
                let label = targetHasSameTabID ? "both workspaces have the tab ID" : "different tabs"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let messageID = try await sendMessageThatIsNotSaved(fixture)
                    let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
                    session.selectedAgent = targetHasSameTabID ? .codexExec : .claudeCode
                    session.pendingAssistantDelta = "Still buffered"

                    let target = try await switchToAnotherWorkspace(fixture, withSameTabID: targetHasSameTabID)

                    try await waitForUserMessages([fixture.savedRowID, messageID], inFileOf: fixture, label)
                    let onDisk = try savedChat(fixture)
                    XCTAssertEqual(onDisk.lastRunState, AgentSessionRunState.cancelled.rawValue, label)
                    XCTAssertEqual(try replies(in: onDisk), ["Still buffered"], label)
                    XCTAssertEqual(onDisk.workspaceID, fixture.workspace.id, label)
                    XCTAssertEqual(onDisk.name, "Saved", "The name comes from the tab in the workspace that was left: \(label).")
                    XCTAssertNil(fixture.viewModel.ownerValidatedSessionIndex[fixture.sessionID], "The new workspace lists the chat: \(label).")
                    if targetHasSameTabID {
                        let shown = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
                        XCTAssertEqual(shown.items.map(\.text), [Self.otherChatText])
                    }
                    let inTarget = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: target)
                    XCTAssertNil(inTarget, label)
                }
            }
        }

        /// The switch doesn't wait for the write. Coming back does, or the chat would load without
        /// the message and a later save would write that over it.
        func testComingBackAfterASwitchWaitsForTheChatsWrite() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let tabID = fixture.tabID
                let writes = PreparationGate()
                defer { writes.open() }
                let messageID = try await sendMessageThatIsNotSaved(fixture)
                holdSaves(of: viewModel, at: writes)

                _ = try await switchToAnotherWorkspace(fixture)
                try await waitUntil("the write starts") { writes.entryCount == 1 }
                XCTAssertNil(viewModel.sessions[tabID], "The switch didn't finish while the write was held.")

                try await switchWorkspace(of: fixture, to: fixture.workspace.id)
                let reopening = Task { await viewModel.ensureSessionReady(tabID: tabID) }
                defer { reopening.cancel() }
                for _ in 0 ..< 200 {
                    await Task.yield()
                }
                XCTAssertEqual(viewModel.sessions[tabID]?.isSavedChatLoaded, false, "The load didn't wait for the write.")

                writes.open()
                try await waitUntil("the chat loads") { viewModel.sessions[tabID]?.isSavedChatLoaded == true }
                XCTAssertEqual(userMessages(in: viewModel.sessions[tabID]?.items ?? []), [fixture.savedRowID, messageID])
            }
        }

        /// A save that started before the message must not end up as the last one.
        func testSwitchingDuringASaveWritesTheNewerMessageLast() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                let writes = PreparationGate()
                defer { writes.open() }
                let held = try await loadSavedChat(fixture)
                holdSaves(of: viewModel, at: writes)
                viewModel.renameSession(tabID: fixture.tabID, to: "Renamed before the message")
                let firstSave = Task { await viewModel.flushSave(for: fixture.tabID) }
                defer { firstSave.cancel() }
                try await waitUntil("the first save is writing") { writes.entryCount == 1 }
                let messageID = send("Sent during the save", in: held.session)

                _ = try await switchToAnotherWorkspace(fixture)
                XCTAssertEqual(writes.entryCount, 1, "The copy didn't wait for the save in flight.")
                writes.open()

                try await waitForUserMessages([fixture.savedRowID, messageID], inFileOf: fixture)
                XCTAssertEqual(writes.entryCount, 2)
            }
        }

        /// The editor stores its text for the old tab after a switch, which creates a new session for
        /// a chat of the other workspace. Looking for that chat in the active workspace finds nothing,
        /// and a save would replace the chat with an empty one.
        func testChatOfTheWorkspaceThatWasLeftIsLoadedFromThere() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let viewModel = fixture.viewModel
                _ = try await loadSavedChat(fixture)
                let target = try await switchToAnotherWorkspace(fixture)

                viewModel.storeEditorDraftText(for: fixture.tabID, "Stored after the switch")
                viewModel.addPendingTaggedFile(tabID: fixture.tabID, relativePath: "Sources/Tagged.swift")
                let reopened = await viewModel.ensureSessionReady(tabID: fixture.tabID)
                XCTAssertEqual(reopened.items.map(\.id), [fixture.savedRowID])
                await viewModel.flushSave(for: fixture.tabID)
                // The approval store can still send the session its starting Auto Edit value. That
                // counts as a change, and the next save takes it.
                try await waitUntil("an ordinary save goes to the chat's own workspace, too") { !reopened.isDirty }
                XCTAssertNil(viewModel.ownerValidatedSessionIndex[fixture.sessionID], "The active workspace lists the chat.")
                try await closeWindow(fixture)

                XCTAssertEqual(try userMessages(in: savedChat(fixture)), [fixture.savedRowID])
                let inTarget = try await AgentSessionDataService.shared.loadAgentSession(id: fixture.sessionID, for: target)
                XCTAssertNil(inTarget)
            }
        }

        /// Closing a window drops its sessions too. It returns once the chat is written, because the
        /// app can quit right after. A session created before any workspace was active doesn't
        /// remember one, and its chat is saved to the workspace with its tab.
        func testClosingTheWindowSavesAMessageSentJustBefore() async throws {
            for remembersWorkspace in [true, false] {
                let label = remembersWorkspace ? "remembers its workspace" : "doesn't remember a workspace"
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let messageID = try await sendMessageThatIsNotSaved(fixture)
                    let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
                    session.pendingAssistantDelta = "Still buffered"
                    if !remembersWorkspace {
                        session.workspaceID = nil
                    }

                    try await closeWindow(fixture)

                    let onDisk = try savedChat(fixture)
                    XCTAssertEqual(try userMessages(in: onDisk), [fixture.savedRowID, messageID], label)
                    XCTAssertEqual(try replies(in: onDisk), ["Still buffered"], label)
                    XCTAssertEqual(onDisk.lastRunState, AgentSessionRunState.cancelled.rawValue, label)
                }
            }
        }

        // MARK: - Two windows

        /// Another window reads a chat only once every write of it has ended, also one that was added while
        /// it waited. Otherwise its next save would put the old content back.
        func testAWindowReadsAChatAfterAnotherWindowsWrites() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let session = try await loadSavedChat(fixture).session
                let writes = PreparationGate()
                defer { writes.open() }
                holdSaves(of: fixture.viewModel, at: writes)
                fixture.viewModel.renameSession(tabID: fixture.tabID, to: "Renamed")
                let save = Task { await fixture.viewModel.flushSave(for: fixture.tabID) }
                try await waitUntil("window 1 writes the chat") { writes.entryCount == 1 }

                await withSecondWindow(fixture) { second in
                    let load = Task { await second.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID) }
                    try await Task.sleep(nanoseconds: 100_000_000)
                    let messageID = send("Sent during the first write", in: session)
                    _ = try await switchToAnotherWorkspace(fixture)
                    writes.open()
                    writes.close()
                    await save.value
                    try await waitUntil("the last write begins") { writes.entryCount == 2 }
                    // Gives the load time to finish, which it must not do while the last write is held.
                    try await Task.sleep(nanoseconds: 200_000_000)
                    writes.open()
                    let loaded = await load.value
                    XCTAssertEqual(userMessages(in: loaded.items), [fixture.savedRowID, messageID])
                }
            }
        }

        /// An agent asks for the transcript of a chat that its window hasn't opened. The newest copy still
        /// waits behind another write, and the transcript has to have it.
        func testTranscriptOfAChatThatIsNotOpenWaitsForItsWrites() async throws {
            for op in ["get_log", "extract_handoff"] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let session = try await loadSavedChat(fixture).session
                    let writes = PreparationGate()
                    defer { writes.open() }
                    holdSaves(of: fixture.viewModel, at: writes)
                    fixture.viewModel.renameSession(tabID: fixture.tabID, to: "Renamed")
                    let save = Task { await fixture.viewModel.flushSave(for: fixture.tabID) }
                    try await waitUntil("window 1 writes the chat") { writes.entryCount == 1 }
                    _ = send("Sent during the write", in: session)
                    _ = try await switchToAnotherWorkspace(fixture)

                    await withSecondWindow(fixture) { second in
                        let service = makeAgentManageService(second)
                        let answer = Task {
                            try await service.execute(args: ["op": .string(op), "session_id": .string(fixture.sessionID.uuidString)])
                        }
                        // Gives the read time to finish, which it must not do while the writes are held.
                        try await Task.sleep(nanoseconds: 200_000_000)
                        XCTAssertNil(second.agentModeViewModel.sessions[fixture.tabID], "Precondition: window 2 hasn't opened the chat.")
                        writes.open()
                        await save.value
                        let transcript = try await String(describing: answer.value)
                        XCTAssertTrue(transcript.contains("Sent during the write"), op)
                    }
                }
            }
        }

        /// An agent resumes one chat and cleans up another while the first write of each still waits.
        func testAgentManageLooksAChatUpAfterItsWrites() async throws {
            try await withSavedTabFixture { fixture in
                let writes = PreparationGate()
                defer { writes.open() }
                let resumed = UUID()
                let cleaned = UUID()
                for id in [resumed, cleaned] {
                    let chat = AgentSession(
                        id: id,
                        workspaceID: fixture.workspace.id,
                        composeTabID: UUID(),
                        name: "Started by MCP",
                        isMCPOriginated: true
                    )
                    _ = AgentSavedChats.shared.write(sessionID: id) {
                        await writes.enterAndWait()
                        return try await AgentSessionDataService.shared.saveAgentSession(chat, for: fixture.workspace)
                    }
                }
                let service = makeAgentManageService(fixture.window)
                @MainActor func cleanUp(_ id: UUID) async throws -> String {
                    try await String(describing: cleanUpSessions([id], using: service))
                }
                // The first call prepares more than the later ones, so it isn't the one that is timed.
                _ = try await cleanUp(UUID())

                let lookup = Task {
                    try await fixture.viewModel.mcpResolveSessionID(reference: resumed.uuidString, workspace: fixture.workspace)
                }
                let cleanup = Task { try await cleanUp(cleaned) }
                // Gives both time to finish, which they must not do while the writes are held.
                try await Task.sleep(nanoseconds: 200_000_000)
                writes.open()

                let found = try await lookup.value
                XCTAssertEqual(found, resumed)
                let reply = try await cleanup.value
                await AgentSavedChats.shared.waitForAllWrites()
                let remaining = try await AgentSessionDataService.shared.loadAgentSession(id: cleaned, for: fixture.workspace)
                XCTAssertNil(remaining, reply)
            }
        }

        /// Window 2 takes a chat while window 1 starts a turn in it. Only the one that came first succeeds.
        func testOnlyOneOfAStartAndATakeOfAChatSucceeds() async throws {
            for startsFirst in [true, false] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    let viewModel = fixture.viewModel
                    let first = try await loadSavedChat(fixture).session
                    viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                    let start = StartupTestHeldGate()
                    viewModel.test_beforeStartMessageAugmentation = { _ in await start.wait() }
                    let writes = PreparationGate()
                    defer {
                        start.release()
                        writes.open()
                    }
                    _ = addTurn("Second", in: first)
                    first.saveDebounceTask?.cancel()

                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        if startsFirst {
                            XCTAssertEqual(viewModel.submitUserTurn(text: "Asked in window 1", tabID: tabID), .submitted)
                            let other = await model.ensureSessionReady(tabID: tabID)
                            XCTAssertFalse(other.isSavedChatLoaded)
                            XCTAssertEqual(other.chatInOtherWindow, .running)
                            XCTAssertTrue(viewModel.sessions[tabID] === first)
                            XCTAssertNotNil(first.unresolvedStartupTicket, "The take ended the start.")
                            start.release()
                            await viewModel.cancelAgentRun(tabID: tabID)
                        } else {
                            holdSaves(of: viewModel, at: writes)
                            let take = Task { await model.ensureSessionReady(tabID: tabID) }
                            try await waitUntil("window 1 saves the chat before it lets go") { writes.entryCount == 1 }
                            XCTAssertEqual(
                                viewModel.submitUserTurn(text: "Asked in window 1", tabID: tabID),
                                .blocked(message: AgentChatInOtherWindow.open.message)
                            )
                            writes.open()
                            let other = await take.value
                            XCTAssertTrue(other.isSavedChatLoaded)
                            XCTAssertEqual(other.items.map(\.text), ["RP1526 saved transcript", "Second"])
                            XCTAssertNil(first.unresolvedStartupTicket)
                            XCTAssertEqual(viewModel.sessions[tabID]?.hasLoadedPersistedState, false)
                        }
                    }
                }
            }
        }

        /// Window 2 took the chat and added a turn. Whatever window 1 does with the chat after that, the turn
        /// stays in the file. The rename makes the chat one that has to be saved.
        func testAWindowWithoutTheChatNeverReplacesAnotherWindowsTurn() async throws {
            typealias Step = @MainActor (SavedTabFixture) async throws -> Void
            let steps: [(label: String, step: Step)] = [
                ("save", { await $0.viewModel.flushSave(for: $0.tabID) }),
                ("archive", { _ = await $0.prompt.stashTab($0.tabID) }),
                ("workspace switch", { _ = try await self.switchToAnotherWorkspace($0) }),
                ("window close", { try await self.closeWindow($0) })
            ]
            for (label, step) in steps {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    _ = try await loadSavedChat(fixture)
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        let other = await model.ensureSessionReady(tabID: fixture.tabID)
                        let added = addTurn("Second", in: other)
                        await model.flushSave(for: fixture.tabID)

                        fixture.viewModel.renameSession(tabID: fixture.tabID, to: "Renamed")
                        try await step(fixture)

                        await AgentSavedChats.shared.waitForAllWrites()
                        XCTAssertEqual(try userMessages(in: savedChat(fixture)), [fixture.savedRowID, added], label)
                        await model.flushSave(for: fixture.tabID)
                        let saved = try savedChat(fixture)
                        XCTAssertEqual(try userMessages(in: saved), [fixture.savedRowID, added], "\(label), then a save in window 2")
                        XCTAssertEqual(saved.name, "Renamed", label)
                    }
                }
            }
        }

        /// The unsent message with its attachments and workflow, a message that waited, and the Auto Edit
        /// switch go to window 2 with the chat and come back with it, each once. The switch counts there
        /// before a tool can edit, also when it was made right before.
        func testAChatTakesItsUnsentMessageAndSettingsAlong() async throws {
            let image = AgentImageAttachment(source: .url("https://example.invalid/image.png"))
            let file = AgentTaggedFileAttachment(relativePath: "Sources/Tagged.swift", displayName: "Tagged.swift")
            let workflow = AgentWorkflow.build.definition
            try await withGlobalAutoEditDefault(true) {
                try await withSavedTabFixture(selectsTab: true, savedAutoEditEnabled: true) { fixture in
                    let tabID = fixture.tabID
                    let viewModel = fixture.viewModel
                    let first = try await loadSavedChat(fixture).session
                    viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                    first.runState = .waitingForApproval
                    XCTAssertEqual(viewModel.submitUserTurn(text: "Waited", tabID: tabID), .submitted)
                    first.runState = .completed
                    XCTAssertEqual(first.pendingInstructions.count, 1, "Precondition: a message waits.")
                    first.pendingImageAttachments = [image]
                    first.pendingTaggedFileAttachments = [file]
                    first.selectedWorkflow = workflow
                    viewModel.storeEditorDraftText(for: tabID, "Typed")

                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        model.setAgentModeActive(true)
                        try await waitUntil("window 2 shows where the chat is") {
                            model.ui.transcript.snapshot.panePresentation == .inOtherWindow(.open, showsMessageBox: false)
                        }
                        XCTAssertTrue(viewModel.sessions[tabID] === first)

                        viewModel.setAutoEditEnabled(false)
                        model.continueChatHere(tabID: tabID)
                        try await waitUntil("window 2 has the chat") { model.sessions[tabID]?.isSavedChatLoaded == true }
                        let shown = viewModel.ui.transcript.snapshot.panePresentation
                        XCTAssertEqual(shown, .inOtherWindow(.open, showsMessageBox: false))
                        // The message box stores its text once more when the pane removes it.
                        viewModel.storeEditorDraftText(for: tabID, "Typed")

                        @MainActor func assertAllOnce(in model: AgentModeViewModel, _ label: String) async throws {
                            let session = try XCTUnwrap(model.sessions[tabID])
                            XCTAssertEqual(session.draftText.components(separatedBy: "Typed").count, 2, "\(label): \(session.draftText)")
                            XCTAssertEqual(session.draftText.components(separatedBy: "Waited").count, 2, "\(label): \(session.draftText)")
                            XCTAssertEqual(session.pendingImageAttachments, [image], label)
                            XCTAssertEqual(session.pendingTaggedFileAttachments, [file], label)
                            XCTAssertEqual(session.selectedWorkflow?.id, workflow.id, label)
                            XCTAssertFalse(session.autoEditEnabled, label)
                            let applies = await model.applyEditsApprovalStore.autoEditEnabled(for: model.applyEditsScope(for: tabID))
                            XCTAssertFalse(applies, "\(label): edits don't wait for a review")
                        }
                        try await assertAllOnce(in: model, "window 2")

                        viewModel.continueChatHere(tabID: tabID)
                        try await waitUntil("window 1 has the chat again") { viewModel.sessions[tabID]?.isSavedChatLoaded == true }
                        try await assertAllOnce(in: viewModel, "window 1")
                        XCTAssertEqual(model.sessions[tabID]?.hasLoadedPersistedState, false)
                    }
                }
            }
        }

        /// A window that shows where the chat is follows its use there. It loads the chat once a run there
        /// has ended or the window is gone, but not right after another window took it, because an agent
        /// that took it still has to start its run.
        func testAWindowLoadsAWaitingChatWhenItsUseElsewhereEnds() async throws {
            for endsWith in ["run", "window close", "workspace switch"] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    _ = try await loadSavedChat(fixture)
                    let viewModel = fixture.viewModel
                    @MainActor func pane() -> AgentTranscriptPanePresentation {
                        viewModel.ui.transcript.snapshot.panePresentation
                    }
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        let other = await model.ensureSessionReady(tabID: tabID)
                        XCTAssertTrue(other.isSavedChatLoaded)
                        // Gives window 1 time to take the chat back, which it must not do yet.
                        try await Task.sleep(nanoseconds: 100_000_000)
                        XCTAssertTrue(model.sessions[tabID] === other, endsWith)
                        XCTAssertEqual(pane(), .inOtherWindow(.open, showsMessageBox: false), endsWith)

                        let run = other.beginRunAttempt(source: "test")
                        let question = send("Asked in window 2", in: other)
                        XCTAssertEqual(pane(), .inOtherWindow(.running, showsMessageBox: false), endsWith)
                        viewModel.continueChatHere(tabID: tabID)
                        try await waitUntil("the refused take ends") { viewModel.sessions[tabID]?.persistedLoadTask == nil }
                        XCTAssertTrue(model.sessions[tabID] === other, "\(endsWith): the take ended the run")

                        XCTAssertTrue(other.endRunAttempt(ifCurrent: run, source: "test"))
                        switch endsWith {
                        case "run":
                            other.runState = .completed
                        case "window close":
                            await model.prepareForWindowClose()
                        default:
                            let target = addTemporaryWorkspace("Elsewhere", repoPaths: [], to: second.workspaceManager)
                            await second.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "test")
                        }
                        try await waitUntil("window 1 has the chat after the \(endsWith)") { viewModel.sessions[tabID]?.isSavedChatLoaded == true }
                        try XCTAssertEqual(userMessages(in: XCTUnwrap(viewModel.sessions[tabID]).items), [fixture.savedRowID, question], endsWith)
                    }
                }
            }
        }

        /// Window 1 can't save the chat, or can't save what was typed while its Claude process ended, so it
        /// keeps the chat with that text. Once the folder is writable, window 2 gets it.
        func testAChatThatCannotBeSavedStaysInItsWindow() async throws {
            for failsAfterTheProcess in [false, true] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let label = "fails after the process: \(failsAfterTheProcess)"
                    let tabID = fixture.tabID
                    let first = try await loadSavedChat(fixture).session
                    let recorder = StartupTestClaudeRecorder()
                    let shutdown = StartupTestHeldGate()
                    recorder.shutdownHold = shutdown
                    defer { shutdown.release() }
                    first.selectedAgent = .claudeCode
                    first.claudeController = recorder.makeRuntime(runID: UUID())
                    let folder = fixture.savedFileURL.deletingLastPathComponent().path
                    let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions])
                    defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder) }
                    @MainActor func typeWithoutBeingAbleToSave() throws {
                        fixture.viewModel.storeEditorDraftText(for: tabID, "Typed")
                        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
                    }
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        if !failsAfterTheProcess {
                            try typeWithoutBeingAbleToSave()
                        }
                        let take = Task { await model.ensureSessionReady(tabID: tabID) }
                        if failsAfterTheProcess {
                            try await waitUntil("Claude's process ends") { shutdown.isWaiting }
                            try typeWithoutBeingAbleToSave()
                            shutdown.release()
                        }
                        let refused = await take.value
                        XCTAssertEqual(refused.chatInOtherWindow, .notSaved, label)
                        XCTAssertTrue(fixture.viewModel.sessions[tabID] === first, label)
                        XCTAssertTrue(first.isSavedChatLoaded, "\(label): window 1 can't use the chat any more")
                        XCTAssertEqual(first.draftText, "Typed", label)

                        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder)
                        shutdown.release()
                        let run = try await beginAgentRun(on: first, status: .running)
                        first.runState = .running
                        first.pendingAskUser = AgentAskUserPendingState(
                            interaction: AgentAskUserInteraction(
                                title: nil, context: nil, timeoutSeconds: 60,
                                questions: [AgentAskUserQuestion(id: "choice", question: "Which one?", allowsCustom: true)]
                            )
                        )
                        fixture.viewModel.reconcileInteractiveRunState(first)
                        try await waitUntil("a waiting agent_run gets the question (\(label))") {
                            await AgentRunSessionStore.snapshot(for: run)?.interaction != nil
                        }
                        first.pendingAskUser = nil
                        first.runState = .completed
                        first.mcpControlContext = nil
                        await AgentRunSessionStore.cleanup(registration: run)

                        let other = await model.ensureSessionReady(tabID: tabID)
                        XCTAssertEqual(other.draftText, "Typed", label)
                    }
                }
            }
        }

        /// Every save of the workspace also saves the chat on screen. One that comes while window 1 lets go
        /// of the chat doesn't count as a failed save.
        func testAWorkspaceSaveDuringATakeDoesNotKeepTheChat() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                _ = try await loadSavedChat(fixture)
                viewModel.storeEditorDraftText(for: tabID, "Typed")
                let writes = PreparationGate()
                defer { writes.open() }
                holdSaves(of: viewModel, at: writes)
                await withSecondWindow(fixture) { second in
                    let take = Task { await second.agentModeViewModel.ensureSessionReady(tabID: tabID) }
                    try await waitUntil("window 1 saves the chat") { writes.entryCount == 1 }
                    await viewModel.flushSave(for: tabID)
                    writes.open()
                    let other = await take.value
                    XCTAssertNil(other.chatInOtherWindow)
                    XCTAssertTrue(other.isSavedChatLoaded)
                    XCTAssertEqual(other.draftText, "Typed")
                }
            }
        }

        /// Window 2 takes the chat while window 1 stashes it. The stash writes the chat once more when it
        /// drops it, and window 2 reads the chat only after that, so the text it adds stays in the file.
        func testAStashNeverReplacesTextOfTheWindowThatTakesTheChat() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                _ = try await loadSavedChat(fixture)
                viewModel.renameSession(tabID: tabID, to: "Renamed")
                let writes = PreparationGate()
                defer { writes.open() }
                holdSaves(of: viewModel, at: writes)
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let archive = Task { await fixture.prompt.stashTab(tabID) }
                    try await waitUntil("window 1 saves the chat") { writes.entryCount == 1 }
                    let take = Task { await model.ensureSessionReady(tabID: tabID) }
                    await viewModel.flushSave(for: tabID)
                    writes.open()
                    let other = await take.value
                    XCTAssertTrue(other.isSavedChatLoaded)
                    model.storeEditorDraftText(for: tabID, "Typed in window 2")
                    await model.flushSave(for: tabID)
                    _ = await archive.value
                    await AgentSavedChats.shared.waitForAllWrites()
                    XCTAssertEqual(try savedChat(fixture).unsentMessage?.text, "Typed in window 2")
                }
            }
        }

        /// Claude's background work can start a turn by itself, so it keeps the chat in its window. After
        /// that, its process ends before the other window reads the chat, and the conversation that it only
        /// names while it ends goes along.
        func testClaudesProcessEndsBeforeAnotherWindowReadsTheChat() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let first = try await loadSavedChat(fixture).session
                let recorder = StartupTestClaudeRecorder()
                first.selectedAgent = .claudeCode
                first.claudeController = recorder.makeRuntime(runID: UUID())
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    recorder.probeReportsLiveBackgroundTasks = true
                    let refused = await model.ensureSessionReady(tabID: tabID)
                    XCTAssertEqual(refused.chatInOtherWindow, .backgroundWork)
                    XCTAssertEqual(recorder.shutdownsStarted, 0)

                    recorder.probeReportsLiveBackgroundTasks = false
                    let shutdown = StartupTestHeldGate()
                    recorder.shutdownHold = shutdown
                    defer { shutdown.release() }
                    let take = Task { await model.ensureSessionReady(tabID: tabID) }
                    try await waitUntil("Claude's process ends") { shutdown.isWaiting }
                    try XCTAssertNil(savedChat(fixture).providerSessionID, "Precondition: the file doesn't name the conversation.")
                    XCTAssertEqual(model.sessions[tabID]?.hasLoadedPersistedState, false)
                    shutdown.release()
                    let other = await take.value
                    XCTAssertTrue(other.isSavedChatLoaded)
                    XCTAssertEqual(other.providerSessionID, "startup-test-claude")
                }
            }
        }

        /// Window 1 closes or switches its workspace while window 2 waits for it to let go. Window 2 gets
        /// the chat, and window 1 doesn't get a session for it back.
        func testAWindowThatEndsWhileItLetsGoLeavesTheChatToTheOther() async throws {
            for closes in [true, false] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    let first = try await loadSavedChat(fixture).session
                    let added = addTurn("Second", in: first)
                    first.saveDebounceTask?.cancel()
                    let writes = PreparationGate()
                    defer { writes.open() }
                    holdSaves(of: fixture.viewModel, at: writes)
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        let take = Task { await model.ensureSessionReady(tabID: tabID) }
                        try await waitUntil("window 1 saves the chat") { writes.entryCount == 1 }
                        let end = Task {
                            if closes {
                                try await closeWindow(fixture)
                            } else {
                                _ = try await switchToAnotherWorkspace(fixture)
                            }
                        }
                        try await Task.sleep(nanoseconds: 50_000_000)
                        writes.open()
                        try await end.value
                        let other = await take.value
                        XCTAssertTrue(other.isSavedChatLoaded, "closes: \(closes)")
                        XCTAssertEqual(userMessages(in: other.items), [fixture.savedRowID, added], "closes: \(closes)")
                        XCTAssertTrue(AgentSavedChats.shared.holder(of: fixture.sessionID) === other, "closes: \(closes)")
                    }
                }
            }
        }

        /// Window 2 closes or switches its workspace while window 1 lets go of the chat, so no window takes
        /// it. Window 1 gets it back by itself.
        func testAWindowGetsItsChatBackWhenTheOtherOneEndsDuringTheTake() async throws {
            for closes in [true, false] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    let viewModel = fixture.viewModel
                    let first = try await loadSavedChat(fixture).session
                    let added = addTurn("Second", in: first)
                    first.saveDebounceTask?.cancel()
                    let writes = PreparationGate()
                    defer { writes.open() }
                    holdSaves(of: viewModel, at: writes)
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        let take = Task { await model.ensureSessionReady(tabID: tabID) }
                        try await waitUntil("window 1 saves the chat") { writes.entryCount == 1 }
                        let end = Task {
                            if closes {
                                await model.prepareForWindowClose()
                            } else {
                                let target = addTemporaryWorkspace("Elsewhere", repoPaths: [], to: second.workspaceManager)
                                await second.workspaceManager.switchWorkspace(to: target, saveState: false, reason: "test")
                            }
                        }
                        try await waitUntil("window 2 gives up the take") { model.sessions[tabID]?.persistedLoadTask == nil }
                        writes.open()
                        await end.value
                        _ = await take.value
                        try await waitUntil("window 1 has the chat again (closes: \(closes))") { viewModel.sessions[tabID]?.isSavedChatLoaded == true }
                        let back = try XCTUnwrap(viewModel.sessions[tabID])
                        XCTAssertFalse(back === first, "closes: \(closes), precondition: window 1 had let go of the chat")
                        XCTAssertEqual(userMessages(in: back.items), [fixture.savedRowID, added], "closes: \(closes)")
                        XCTAssertTrue(AgentSavedChats.shared.holder(of: fixture.sessionID) === back, "closes: \(closes)")
                        if case .inOtherWindow = viewModel.ui.transcript.snapshot.panePresentation {
                            XCTFail("closes: \(closes), window 1 shows the chat as being elsewhere")
                        }
                    }
                }
            }
        }

        /// A Codex message waits for an earlier send when window 2 takes the chat. Its turn comes at that
        /// moment. It starts nothing and goes along as unsent text.
        func testAQueuedCodexMessageGoesAlongAsUnsentText() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                let first = try await loadSavedChat(fixture).session
                viewModel.test_agentAvailabilityForRunOverride = { _ in true }
                first.selectedAgent = .codexExec
                let gate = first.codexDispatchSerialGate
                let earlierSend = gate.issueTicket()
                first.runState = .running
                XCTAssertEqual(viewModel.submitUserTurn(text: "Queued", tabID: tabID), .submitted)
                first.runState = .completed
                XCTAssertNil(first.unresolvedStartupTicket, "Precondition: the message only waits.")
                await withSecondWindow(fixture) { second in
                    let take = Task { await second.agentModeViewModel.ensureSessionReady(tabID: tabID) }
                    for _ in 0 ..< 10000 where first.lettingGo == nil {
                        await Task.yield()
                    }
                    XCTAssertNotNil(first.lettingGo, "Precondition: the take has begun.")
                    gate.finish(earlierSend)
                    let other = await take.value
                    XCTAssertTrue(other.isSavedChatLoaded)
                    XCTAssertEqual(other.draftText, "Queued")
                    XCTAssertEqual(other.items.map(\.text), ["RP1526 saved transcript"])
                }
            }
        }

        /// Window 1 closes during a save after which it wants to save again. Window 2 gets the chat and saves
        /// a new turn before that second save comes. The turn stays in the file.
        func testAWindowThatHasLetGoNeverSavesTheChatAgain() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                let first = try await loadSavedChat(fixture).session
                // Another tab's process ends slowly, so window 1 still exists by then.
                let recorder = StartupTestClaudeRecorder()
                let shutdown = StartupTestHeldGate()
                recorder.shutdownHold = shutdown
                let slow = viewModel.session(for: UUID())
                slow.selectedAgent = .claudeCode
                slow.claudeController = recorder.makeRuntime(runID: UUID())
                let secondTurn = addTurn("Second", in: first)
                let writes = PreparationGate()
                defer {
                    writes.open()
                    shutdown.release()
                }
                holdSaves(of: viewModel, at: writes)
                let save = Task { await viewModel.flushSave(for: tabID) }
                try await waitUntil("window 1 saves the chat") { writes.entryCount == 1 }
                await viewModel.flushSave(for: tabID)
                let close = Task { await viewModel.prepareForWindowClose() }
                try await waitUntil("window 1 lets go of the chat") { first.window == nil }
                writes.open()
                await save.value
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let other = await model.ensureSessionReady(tabID: tabID)
                    let thirdTurn = addTurn("Third", in: other)
                    await model.flushSave(for: tabID)
                    let secondSave = try XCTUnwrap(first.saveDebounceTask, "Precondition: window 1 wants to save again.")
                    await secondSave.value
                    await AgentSavedChats.shared.waitForAllWrites()
                    XCTAssertEqual(try userMessages(in: savedChat(fixture)), [fixture.savedRowID, secondTurn, thirdTurn])
                }
                shutdown.release()
                await close.value
            }
        }

        /// Window 2 selects the chat while window 1 closes and waits for Claude's process. The process ends
        /// once, and window 2 reads the chat only after that.
        func testATakeWaitsForTheCloseOfTheOtherWindow() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let first = try await loadSavedChat(fixture).session
                let recorder = StartupTestClaudeRecorder()
                let shutdown = StartupTestHeldGate()
                recorder.shutdownHold = shutdown
                defer { shutdown.release() }
                first.selectedAgent = .claudeCode
                first.claudeController = recorder.makeRuntime(runID: UUID())
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let close = Task { await fixture.viewModel.prepareForWindowClose() }
                    try await waitUntil("window 1 ends Claude's process") { shutdown.isWaiting }
                    let take = Task { await model.ensureSessionReady(tabID: tabID) }
                    try await waitUntil("window 2 asks for the chat") { model.sessions[tabID]?.persistedLoadTask != nil }
                    try await Task.sleep(nanoseconds: 100_000_000)
                    XCTAssertEqual(model.sessions[tabID]?.hasLoadedPersistedState, false, "Window 2 didn't wait for the process.")
                    shutdown.release()
                    await close.value
                    let other = await take.value
                    XCTAssertTrue(other.isSavedChatLoaded)
                    XCTAssertEqual(other.providerSessionID, "startup-test-claude")
                    XCTAssertEqual(recorder.shutdownsStarted, 1)
                }
            }
        }

        /// An agent in window 2 reads the chat's transcript while window 1 still loads the chat. Then a link
        /// opens another chat in that tab. The agent gets the chat it asked for.
        func testReadingAChatNeverReturnsAnotherChatOfItsTab() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                fixture.gate.open()
                let linkedChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: tabID, name: "Linked")
                    .withItems([.user("Sent in the linked chat")])
                _ = try await AgentSessionDataService.shared.saveAgentSession(linkedChat, for: fixture.workspace)
                let earlierWrite = PreparationGate()
                defer { earlierWrite.open() }
                _ = AgentSavedChats.shared.write(sessionID: fixture.sessionID) { await earlierWrite.enterAndWait() }
                viewModel.setAgentModeActive(true)
                try await waitUntil("window 1 loads the chat") { AgentSavedChats.shared.holder(of: fixture.sessionID) != nil }
                await withSecondWindow(fixture) { second in
                    let service = makeAgentManageService(second)
                    let log = Task {
                        try await service.execute(args: ["op": .string("get_log"), "session_id": .string(fixture.sessionID.uuidString)])
                    }
                    // Nothing suspends between the mark and the wait for window 1's load.
                    var isReading = false
                    let read = Task {
                        isReading = true
                        return await second.agentModeViewModel.sessionInOtherWindow(fixture.sessionID, workspaceID: fixture.workspace.id)
                    }
                    try await waitUntil("a reader waits for window 1's load") { isReading }
                    let linked = await viewModel.activateRoutedAgentSession(
                        tabID: tabID, sessionID: linkedChat.id, workspace: fixture.workspace
                    )
                    XCTAssertEqual(linked, .ready, "Precondition: window 1 opened the other chat.")
                    earlierWrite.open()
                    let readChat = await read.value
                    XCTAssertNil(readChat, "The reader got \(readChat?.items.map(\.text) ?? [])")
                    let text = try await String(describing: log.value)
                    XCTAssertTrue(text.contains("RP1526 saved transcript"), text)
                    XCTAssertFalse(text.contains("Sent in the linked chat"), text)
                }
            }
        }

        /// Window 2 has unsent text and a workflow for a chat that window 1 has. A link to another chat in that
        /// tab is refused until the text is gone. The other chat then opens with its own workflow.
        func testALinkNeverTakesUnsentTextOfAWaitingChatAlong() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                _ = try await loadSavedChat(fixture)
                var linkedChat = AgentSession(workspaceID: fixture.workspace.id, composeTabID: tabID, name: "Linked")
                    .withItems([.user("Sent in the linked chat")])
                let linkedWorkflowID = AgentWorkflow.build.definition.id
                linkedChat.unsentMessage = AgentUnsentMessage(text: "", images: [], taggedFiles: [], workflowID: linkedWorkflowID)
                let linkedURL = try await AgentSessionDataService.shared.saveAgentSession(linkedChat, for: fixture.workspace)
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let waiting = await model.ensureSessionReady(tabID: tabID, takesShownChat: false)
                    XCTAssertEqual(waiting.chatInOtherWindow, .open)
                    model.storeEditorDraftText(for: tabID, "For the first chat")
                    model.selectWorkflow(AgentWorkflow.review.definition)
                    XCTAssertEqual(waiting.selectedWorkflow?.id, AgentWorkflow.review.definition.id, "Precondition: the pane has a workflow.")
                    var warnings: [String] = []
                    second.test_warningObserver = { title, _ in warnings.append(title) }

                    let route = AgentSessionDeepLinkRoute(workspaceID: fixture.workspace.id, tabID: tabID, sessionID: linkedChat.id)
                    let result = await second.routeToAgentSession(route)

                    XCTAssertEqual(result, .blockedByUnsentText)
                    XCTAssertEqual(warnings, ["Chat Not Opened"])
                    XCTAssertEqual(model.sessions[tabID]?.activeAgentSessionID, fixture.sessionID)
                    XCTAssertEqual(model.sessions[tabID]?.draftText, "For the first chat")

                    // I do what the warning says and open the link again.
                    model.storeEditorDraftText(for: tabID, "")
                    let retry = await second.routeToAgentSession(route)
                    XCTAssertEqual(retry, .routed)
                    let opened = try XCTUnwrap(model.sessions[tabID])
                    XCTAssertEqual(opened.activeAgentSessionID, linkedChat.id)
                    XCTAssertEqual(opened.selectedWorkflow?.id, linkedWorkflowID)
                    opened.isDirty = true
                    await model.flushSave(for: tabID)
                    let linked = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: linkedURL))
                    XCTAssertEqual(linked.unsentMessage?.text, "")
                    XCTAssertEqual(linked.unsentMessage?.workflowID, linkedWorkflowID)
                }
            }
        }

        /// An agent in window 2 can't change the worktrees of a chat that window 1 has, and a new agent
        /// started from the chat's tab there gets them.
        func testWorktreesOfAChatThatAnotherWindowHas() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let sessionID = fixture.sessionID
                let first = try await loadSavedChat(fixture).session
                let binding = AgentSessionWorktreeBinding(
                    id: "binding", repositoryID: "repo", repoKey: "repo", logicalRootPath: fixture.rootURL.path,
                    worktreeID: "worktree", worktreeRootPath: fixture.rootURL.appendingPathComponent("worktree").path, source: "test"
                )
                first.worktreeBindings = [binding]
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    _ = await model.ensureSessionReady(tabID: tabID, takesShownChat: false)
                    let tools = await second.mcpServer.windowMCPTools
                    let manageWorktree = try XCTUnwrap(tools.first { $0.name == MCPWindowToolName.manageWorktree })
                    do {
                        let reply = try await ServerNetworkManager.$currentConnectionID.withValue(UUID()) {
                            try await manageWorktree(["op": "unbind", "session_id": .string(sessionID.uuidString), "all": true])
                        }
                        XCTFail("The unbind reported success: \(reply)")
                    } catch {
                        XCTAssertTrue("\(error)".contains("This chat is open in another window."), "\(error)")
                    }
                    XCTAssertEqual(first.worktreeBindings, [binding])

                    let target = try await model.mcpResolveOrCreateSessionTarget(
                        tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "New agent", parentSessionID: nil,
                        inheritWorktreeBindings: false, expectedWorkspaceID: fixture.workspace.id
                    )
                    try model.mcpReconcileExplicitTabSpawnWorktreeBindings(
                        sourceTabID: tabID, expectedSourceSessionID: sessionID, expectedBindings: [binding], target: target
                    )
                    try model.mcpRequireExplicitTabSpawnWorktreeBindings(
                        sourceTabID: tabID, expectedSourceSessionID: sessionID, expectedBindings: [binding], target: target
                    )
                    XCTAssertEqual(model.sessions[target.tabID]?.worktreeBindings, [binding])
                    XCTAssertTrue(AgentSavedChats.shared.holder(of: sessionID) === first)
                }
            }
        }

        /// Window 2 waits for a chat. It gets the chat once window 1 shows another tab, leaves Agent Mode, or
        /// has finished moving the hidden chat to another worktree.
        func testAWaitingWindowGetsAChatThatIsNoLongerInUse() async throws {
            for release in ["another tab", "Agent Mode closed", "worktree changed"] {
                try await withSavedTabFixture(selectsTab: true) { fixture in
                    let tabID = fixture.tabID
                    let viewModel = fixture.viewModel
                    _ = try await loadSavedChat(fixture)
                    let transition = StartupTestHeldGate()
                    defer { transition.release() }
                    let changesWorktree = release == "worktree changed"
                    if changesWorktree {
                        viewModel.setAgentModeActive(false)
                        viewModel.test_beforeWorktreeBindingCommit = { await transition.wait() }
                        Task { try await viewModel.transitionWorktreeBindings([], forSessionID: fixture.sessionID, intent: .externalManagement) }
                        try await waitUntil("window 1 changes the worktree") { transition.isWaiting }
                    }
                    await withSecondWindow(fixture) { second in
                        let model = second.agentModeViewModel
                        model.setAgentModeActive(true)
                        try await waitUntil("window 2 shows where the chat is (\(release))") {
                            model.ui.transcript.snapshot.panePresentation
                                == .inOtherWindow(changesWorktree ? .running : .open, showsMessageBox: false)
                        }
                        switch release {
                        case "another tab": _ = await viewModel.createAndActivateSessionTab()
                        case "Agent Mode closed": viewModel.setAgentModeActive(false)
                        default: transition.release()
                        }
                        try await waitUntil("window 2 has the chat (\(release))") { model.sessions[tabID]?.isSavedChatLoaded == true }
                    }
                }
            }
        }

        /// The old session's Auto Edit stream ends after its tab got a new session, which keeps its own.
        func testTheOldSessionsApprovalStreamLeavesTheNewSessionAlone() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let viewModel = fixture.viewModel
                let first = try await loadSavedChat(fixture).session
                try await waitUntil("window 1 listens to the store") { first.applyEditsApprovalSubscriptionID != nil }
                let oldStream = try XCTUnwrap(first.applyEditsApprovalSubscriptionTask)
                await withSecondWindow(fixture) { second in
                    _ = await second.agentModeViewModel.ensureSessionReady(tabID: tabID)
                    let replacement = try XCTUnwrap(viewModel.sessions[tabID])
                    XCTAssertFalse(replacement === first)
                    await oldStream.value
                    try await waitUntil("the new session listens to the store") { replacement.applyEditsApprovalSubscriptionID != nil }
                    XCTAssertNotNil(replacement.applyEditsApprovalSubscriptionTask)
                    XCTAssertNil(first.applyEditsApprovalSubscriptionTask)
                }
            }
        }

        /// An agent bound to window 2 reads the chat's worktree and transcript and names the chat, and a deep
        /// link opens the chat's tab there. None of them takes the chat from window 1, which saves the name.
        func testReadingAChatLeavesItInItsWindow() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let first = try await loadSavedChat(fixture).session
                let binding = AgentSessionWorktreeBinding(
                    id: "binding",
                    repositoryID: "repo",
                    repoKey: "repo",
                    logicalRootPath: fixture.rootURL.path,
                    worktreeID: "worktree",
                    worktreeRootPath: fixture.rootURL.appendingPathComponent("worktree").path,
                    source: "test"
                )
                first.worktreeBindings = [binding]
                _ = addTurn("Not saved yet", in: first)
                first.saveDebounceTask?.cancel()
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    let linked = await model.sessionToRead(tabID: tabID)
                    XCTAssertTrue(linked === first)
                    XCTAssertEqual(model.worktreeBindingState(forAgentSessionID: fixture.sessionID, tabID: tabID), .hydrated([binding]))

                    let service = makeAgentManageService(second)
                    let log = try await service.execute(args: ["op": .string("get_log"), "session_id": .string(fixture.sessionID.uuidString)])
                    XCTAssertTrue(String(describing: log).contains("Not saved yet"))

                    let route = await model.activateRoutedAgentSession(tabID: tabID, sessionID: fixture.sessionID, workspace: fixture.workspace)
                    XCTAssertEqual(route, .ready)
                    XCTAssertEqual(model.sessions[tabID]?.chatInOtherWindow, .open)

                    // Window 1 keeps a name that isn't a default one, and window 2 doesn't show the refused title.
                    for (nameInWindow1, applied) in [("Named by hand", nil), ("T2", "Agent's title")] {
                        fixture.viewModel.renameSession(tabID: tabID, to: nameInWindow1)
                        XCTAssertTrue(second.promptManager.renameComposeTab(tabID, to: "T2"))
                        let target = try model.resolveAgentSessionLifecycleMutationTarget(
                            tabID: tabID, expectedSessionID: fixture.sessionID, intent: .setStatus
                        )
                        XCTAssertEqual(try model.renameSession(target: target, to: "Agent's title"), applied)
                        XCTAssertEqual(second.workspaceManager.composeTab(with: tabID)?.name, applied ?? "T2")
                        await fixture.viewModel.flushSave(for: tabID)
                        XCTAssertEqual(try savedChat(fixture).name, applied ?? nameInWindow1)
                    }
                    XCTAssertTrue(fixture.viewModel.sessions[tabID] === first)
                    XCTAssertTrue(first.isSavedChatLoaded)
                }
            }
        }

        /// An agent in window 2 can't use a chat that runs in window 1. Once window 1 has let go of it, the
        /// agent that waited for the run in window 1 still gets its result.
        func testAgentRunKeepsTheResultOfAChatThatAnotherWindowTook() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let tabID = fixture.tabID
                let first = try await loadSavedChat(fixture).session
                await withSecondWindow(fixture) { second in
                    let model = second.agentModeViewModel
                    first.runState = .running
                    let refused = await model.ensureSessionReady(tabID: tabID)
                    XCTAssertThrowsError(try model.requireSavedChatLoadedForMCP(refused)) { error in
                        XCTAssertTrue(
                            "\(error)".contains("This chat is running in another window. Wait until that run ends, or use it from that window."),
                            "\(error)"
                        )
                    }
                    first.runState = .completed

                    let registration = try await beginAgentRun(on: first, status: .completed, preview: "The result")
                    let other = await model.ensureSessionReady(tabID: tabID)
                    XCTAssertTrue(other.isSavedChatLoaded)

                    let poll = try await makeAgentRunService(fixture.window).execute(args: [
                        "op": .string("wait"), "session_id": .string(fixture.sessionID.uuidString), "timeout": .double(1)
                    ])
                    XCTAssertTrue(String(describing: poll).contains("The result"), "\(poll)")
                    await AgentRunSessionStore.cleanup(registration: registration)
                }
            }
        }

        /// An Explore agent has finished in window 1, and window 2 takes its chat. The agent that started it
        /// still gets the result.
        func testAnAgentGetsTheResultOfItsExploreAgentAfterAMove() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let child = try await loadSavedChat(fixture).session
                let parent = try await makeFinishedChild(child, of: .engineer, as: .explore, in: fixture)
                await withSecondWindow(fixture) { second in
                    let moved = await second.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
                    XCTAssertTrue(moved.isSavedChatLoaded, "Precondition: window 2 has the chat.")
                    let service = makeAgentExploreService(fixture.window, caller: parent)
                    for op in ["poll", "wait"] {
                        let reply = try await service.execute(args: [
                            "op": .string(op), "session_id": .string(fixture.sessionID.uuidString)
                        ])
                        XCTAssertTrue(String(describing: reply).contains("The result"), "\(op): \(reply)")
                    }
                }
            }
        }

        /// Window 2 takes the chat of an agent's finished child. The agent's list still has the child, with its
        /// saved state.
        func testAnAgentStillListsItsChildAfterAMove() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let child = try await loadSavedChat(fixture).session
                let parent = try await makeFinishedChild(child, of: .engineer, as: .explore, in: fixture)
                let service = makeAgentManageService(fixture.window, caller: parent)
                func listedStates() async throws -> [String?: String?] {
                    let reply = try await service.execute(args: ["op": .string("list_sessions")])
                    let sessions = try XCTUnwrap(reply.objectValue?["sessions"]?.arrayValue).compactMap(\.objectValue)
                    return Dictionary(uniqueKeysWithValues: sessions.map { ($0["session_id"]?.stringValue, $0["state"]?.stringValue) })
                }
                let before = try await listedStates()
                XCTAssertEqual(before, [fixture.sessionID.uuidString: "completed"], "Precondition: the list has the child.")
                await withSecondWindow(fixture) { second in
                    let moved = await second.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
                    XCTAssertTrue(moved.isSavedChatLoaded, "Precondition: window 2 has the chat.")
                    let after = try await listedStates()
                    XCTAssertEqual(after, before)
                }
            }
        }

        /// Window 2 takes the chat of an agent's finished child. The agent's cleanup leaves the chat alone until
        /// window 2 has closed. Then it deletes the chat and its Codex conversation.
        func testAnAgentCleansUpItsMovedChildOnceNoWindowHasIt() async throws {
            try await withSavedTabFixture(selectsTab: true) { fixture in
                let child = try await loadSavedChat(fixture).session
                child.selectedAgent = .codexExec
                child.codexConversationID = "conversation"
                let parent = try await makeFinishedChild(child, of: .engineer, as: .explore, in: fixture)
                // Window 1 would load the chat again by itself if it showed it.
                fixture.viewModel.setAgentModeActive(false)
                fixture.viewModel.test_setPersistedProviderConversationCleaner { handle, _ in
                    .succeeded(message: handle.conversationID)
                }
                let service = makeAgentManageService(fixture.window, caller: parent)
                func cleanUp(_ list: String) async throws -> [String: Value] {
                    let reply = try await cleanUpSessions([fixture.sessionID], using: service)
                    return try XCTUnwrap(reply.objectValue?[list]?.arrayValue?.first?.objectValue, "\(reply)")
                }
                await withSecondWindow(fixture) { second in
                    let moved = await second.agentModeViewModel.ensureSessionReady(tabID: fixture.tabID)
                    XCTAssertTrue(moved.isSavedChatLoaded, "Precondition: window 2 has the chat.")
                    let skipped = try await cleanUp("skipped_sessions")
                    XCTAssertEqual(skipped["reason"], "open_in_another_window")
                }
                XCTAssertEqual(fixture.viewModel.sessions[fixture.tabID]?.isSavedChatLoaded, false, "Precondition: no window has the chat.")
                let deleted = try await cleanUp("deleted_sessions")
                XCTAssertEqual(deleted["provider_cleanup"]?.objectValue?["message"], "conversation")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.savedFileURL.path))
            }
        }

        // MARK: - Scenario steps

        private func loadSavedChat(_ fixture: SavedTabFixture) async throws -> HeldActivation {
            let held = try await activateSelectedTabAndHoldPreparation(fixture)
            fixture.gate.open()
            await waitForActivations(1, in: fixture, description: "the chat loads")
            return held
        }

        /// Loads the saved chat and adds a user message with a run in progress. The message's save
        /// is still waiting when this returns.
        private func sendMessageThatIsNotSaved(_ fixture: SavedTabFixture) async throws -> UUID {
            let held = try await loadSavedChat(fixture)
            let messageID = send("Sent just before", in: held.session)
            XCTAssertEqual(try Data(contentsOf: fixture.savedFileURL), fixture.savedFileBytes, "Precondition: the file is untouched.")
            return messageID
        }

        /// Adds a user message of a run that has ended.
        private func addTurn(_ text: String, in session: AgentModeViewModel.TabSession) -> UUID {
            let id = send(text, in: session)
            session.runState = .completed
            return id
        }

        private func send(_ text: String, in session: AgentModeViewModel.TabSession) -> UUID {
            session.runState = .running
            let message = AgentChatItem.user(text, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(message)
            XCTAssertTrue(session.isDirty, "Precondition: the message isn't saved.")
            return message.id
        }

        /// A second tab, so that archiving the first one doesn't have to add a new one. Returns its ID, or nil
        /// after failing the test if the window doesn't have the fixture's workspace.
        @discardableResult
        private func addOtherTab(to fixture: SavedTabFixture) -> UUID? {
            let manager = fixture.window.workspaceManager
            guard let index = manager.workspaces.firstIndex(where: { $0.id == fixture.workspace.id }) else {
                XCTFail("The window doesn't have the fixture's workspace.")
                return nil
            }
            let tab = ComposeTabState(name: "Other")
            manager.workspaces[index].composeTabs.append(tab)
            fixture.prompt.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                manager.workspaces[index].composeTabs,
                activeComposeTabID: fixture.tabID
            )
            return tab.id
        }

        /// Makes every save wait at `gate` before it writes.
        private func holdSaves(of viewModel: AgentModeViewModel, at gate: PreparationGate) {
            viewModel.test_setAgentSessionSaver { chat, workspace, itemCount in
                await gate.enterAndWait()
                return try await AgentSessionDataService.shared.saveAgentSession(
                    chat,
                    for: workspace,
                    preparation: .alreadyCanonicalTranscript,
                    trustedCanonicalItemCount: itemCount
                )
            }
        }

        private static let otherChatText = "Message of the other workspace's chat"

        /// Unlike `createWorkspace`, this doesn't tell the other windows. They would read their lists from disk
        /// again, and without the app's shared workspace store that drops the fixture's workspace, which has no file.
        private func addTemporaryWorkspace(
            _ name: String,
            repoPaths: [String],
            to manager: WorkspaceManagerViewModel
        ) -> WorkspaceModel {
            var workspace = WorkspaceModel(name: name, repoPaths: repoPaths)
            workspace.isEphemeral = true
            manager.workspaces.append(workspace)
            return workspace
        }

        /// With `withSameTabID`, the other workspace has a tab with the fixture's tab ID and a saved
        /// chat of its own.
        private func makeOtherWorkspace(_ fixture: SavedTabFixture, withSameTabID: Bool) async throws -> WorkspaceModel {
            let manager = fixture.window.workspaceManager
            let target = addTemporaryWorkspace("Switch target", repoPaths: fixture.workspace.repoPaths, to: manager)
            if withSameTabID {
                let chat = AgentSession(workspaceID: target.id, composeTabID: fixture.tabID, name: "Other tab")
                    .withItems([.user(Self.otherChatText)])
                _ = try await AgentSessionDataService.shared.saveAgentSession(chat, for: target)
                let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == target.id })
                manager.workspaces[index].composeTabs = [ComposeTabState(id: fixture.tabID, name: "Other tab", activeAgentSessionID: chat.id)]
                manager.workspaces[index].activeComposeTabID = fixture.tabID
            }
            return target
        }

        private func switchToAnotherWorkspace(
            _ fixture: SavedTabFixture,
            withSameTabID: Bool = false,
            openingTheGate: Bool = false
        ) async throws -> WorkspaceModel {
            let target = try await makeOtherWorkspace(fixture, withSameTabID: withSameTabID)
            try await switchWorkspace(of: fixture, to: target.id, openingTheGate: openingTheGate)
            return target
        }

        /// Asks for a switch as the user does while work is running, and answers the confirmation.
        /// `onceAnswered` runs right after the answer, before the switch goes on.
        private func requestSwitch(
            of fixture: SavedTabFixture,
            to target: WorkspaceModel,
            allow: Bool,
            onceAnswered check: () -> Void = {}
        ) async throws -> WorkspaceSwitchResult {
            let manager = fixture.window.workspaceManager
            let workspace = try XCTUnwrap(manager.workspace(withID: target.id))
            let request = Task { await manager.requestWorkspaceSwitch(to: workspace) }
            defer { request.cancel() }
            try await waitUntil("the switch asks for confirmation") { manager.pendingSwitchConfirmation != nil }
            try manager.resolveSwitchConfirmation(id: XCTUnwrap(manager.pendingSwitchConfirmation).id, allow: allow)
            check()
            return await request.value
        }

        /// Sends what the fixture's tab holds as the first message of a new chat with New worktree, the way
        /// the composer does. No turn may start.
        private func beginFirstWorktreeSend(
            in fixture: SavedTabFixture,
            openingTab: @escaping @MainActor () async -> UUID?
        ) throws -> Task<AgentModeViewModel.UserTurnSubmissionResult, Never> {
            let viewModel = fixture.viewModel
            let source = viewModel.session(for: fixture.tabID)
            viewModel.selectInitialStartLocation(.newWorktree, for: fixture.tabID)
            let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: source))
            XCTAssertEqual(target.route, .createAgentSessionFromSourceTab, "Precondition: the tab has no chat.")
            XCTAssertEqual(target.expectedInitialStartLocation, .newWorktree, "Precondition: New worktree is chosen.")
            var latch = AgentComposerSubmissionLatch()
            let attempt = try XCTUnwrap(latch.begin(target: target, rawDraftSnapshot: source.draftText))
            guard case let .claimed(claim) = viewModel.claimComposerSubmitAttempt(attempt) else {
                throw WaitTimeout(description: "The first send was refused before it could open a tab.")
            }
            viewModel.test_submitUserTurnResultOverride = { _, _, _ in
                XCTFail("A withdrawn send must not start a turn.")
                return .submitted
            }
            return Task {
                await viewModel.executeComposerSubmitAttempt(
                    text: attempt.rawDraftSnapshot.trimmingCharacters(in: .whitespacesAndNewlines),
                    claim: claim,
                    createAndActivateSessionTab: openingTab
                )
            }
        }

        /// Fills the fixture's tab with an image, a tagged file and a workflow, and `draftText` if there is one,
        /// and sends that as the first message with New worktree. Returns once the new chat's tab is open and
        /// holds the copies. The send then waits at `preparing`.
        private func beginFirstWorktreeSendWithAttachments(
            in fixture: SavedTabFixture,
            draftText: String?,
            holdingAt preparing: PreparationGate
        ) async throws -> (
            message: AgentUnsentMessage,
            newTabID: UUID,
            send: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>
        ) {
            fixture.gate.open()
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let source = viewModel.session(for: tabID)
            let imageURL = fixture.rootURL.appendingPathComponent("first.png")
            try Data("first".utf8).write(to: imageURL)
            source.pendingImageAttachments = [AgentImageAttachment(source: .localFile(path: imageURL.path))]
            viewModel.addPendingTaggedFile(tabID: tabID, relativePath: "README.md")
            viewModel.selectWorkflow(AgentWorkflow.review.definition)
            if let draftText {
                viewModel.storeEditorDraftText(for: tabID, draftText)
            }
            let message = try XCTUnwrap(source.unsentMessage)
            viewModel.test_beforeFirstSendDecision = { await preparing.enterAndWait() }
            let send = try beginFirstWorktreeSend(in: fixture) { await viewModel.createAndActivateSessionTab() }
            await fulfillment(of: [preparing.firstEntry], timeout: Self.waitTimeout)
            let newTabID = try XCTUnwrap(viewModel.currentTabID)
            XCTAssertNotEqual(newTabID, tabID, "Precondition: the new chat's tab is open.")
            let destination = viewModel.session(for: newTabID)
            XCTAssertEqual(destination.pendingImageAttachments, message.images, "Precondition: the new chat has the copies.")
            return (message, newTabID, send)
        }

        /// Checks what the tab's message box holds once its workspace opens again: in the file of the chat
        /// that the tab links to, and in another window whose editor shows the draft twice.
        private func assertTab(
            _ tabID: UUID,
            of fixture: SavedTabFixture,
            reopensWith message: AgentUnsentMessage?,
            _ label: String = ""
        ) async throws {
            await AgentSavedChats.shared.waitForAllWrites()
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.workspace(withID: fixture.workspace.id))
            guard let chatID = workspace.composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID else {
                return XCTFail("The tab has no chat, so its message is lost: \(label).")
            }
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: chatID, for: workspace)
            XCTAssertEqual(saved?.unsentMessage, message, label)
            XCTAssertEqual(saved?.transcript?.turns.count ?? 0, 0, "Nothing was sent: \(label).")
            await withSecondWindow(fixture, opening: workspace) { second in
                let viewModel = second.agentModeViewModel
                let reopened = await viewModel.ensureSessionReady(tabID: tabID)
                assertMessageBox(of: reopened, in: viewModel, holds: message, label)
            }
        }

        /// The reopened tab's message box holds `message`, all of it and once: the editor gets its text whether it
        /// shows nothing yet or already holds that text, and nothing was sent.
        private func assertMessageBox(
            of reopened: AgentModeViewModel.TabSession,
            in viewModel: AgentModeViewModel,
            holds message: AgentUnsentMessage?,
            _ label: String
        ) {
            let tabID = reopened.tabID
            let text = message?.text ?? ""
            XCTAssertEqual(viewModel.mergeDraftForEditor(tabID: tabID, editorText: nil), text, label)
            XCTAssertEqual(viewModel.mergeDraftForEditor(tabID: tabID, editorText: text), text, label)
            XCTAssertEqual(reopened.unsentMessage, message, label)
            XCTAssertTrue(reopened.items.isEmpty, "Nothing was sent: \(label).")
        }

        /// Switches the fixture's window and waits until Agent Mode has dropped the sessions of the
        /// workspace that was left. With `openingTheGate`, a held load is released once Agent Mode has
        /// had time to drop them without it.
        private func switchWorkspace(
            of fixture: SavedTabFixture,
            to workspaceID: UUID,
            openingTheGate: Bool = false
        ) async throws {
            let manager = fixture.window.workspaceManager
            let workspace = try XCTUnwrap(manager.workspaces.first { $0.id == workspaceID })
            await manager.switchWorkspace(to: workspace, saveState: false, reason: "agentTranscriptRestorationBindingTests")
            XCTAssertEqual(manager.activeWorkspaceID, workspaceID, "Precondition: the window switched.")
            if openingTheGate {
                try await Task.sleep(nanoseconds: 100_000_000)
                fixture.gate.open()
            }
            try await waitUntil("Agent Mode handles the switch") {
                !fixture.viewModel.hasPendingWorkspaceSwitchDiscard
            }
        }

        private func closeWindow(_ fixture: SavedTabFixture) async throws {
            var hasClosed = false
            let close = Task {
                await fixture.viewModel.prepareForWindowClose()
                hasClosed = true
            }
            defer { close.cancel() }
            try await waitUntil("Agent Mode closes") { hasClosed }
        }

        private func savedChat(_ fixture: SavedTabFixture) throws -> AgentSession {
            try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: fixture.savedFileURL))
        }

        private func userMessages(in items: [AgentChatItem]) -> [UUID] {
            items.filter { $0.kind == .user }.map(\.id)
        }

        private func userMessages(in chat: AgentSession) throws -> [UUID] {
            try userMessages(in: AgentTranscriptIO.workingSourceItems(from: XCTUnwrap(chat.transcript)))
        }

        private func replies(in chat: AgentSession) throws -> [String] {
            try AgentTranscriptIO.workingSourceItems(from: XCTUnwrap(chat.transcript))
                .filter { $0.kind == .assistant }.map(\.text)
        }

        private func waitForUserMessages(
            _ expected: [UUID],
            inFileOf fixture: SavedTabFixture,
            _ label: String = ""
        ) async throws {
            try await waitUntil("the chat's file holds the messages \(label)") {
                (try? self.userMessages(in: self.savedChat(fixture))) == expected
            }
        }

        /// Restores the archived tab and returns its session once the chat has loaded.
        private func reopenArchivedTab(_ fixture: SavedTabFixture) async throws -> AgentModeViewModel.TabSession {
            let restored = await fixture.prompt.restoreStashedComposeTab(containingTabID: fixture.tabID)
            XCTAssertEqual(restored?.id, fixture.tabID, "Precondition: the archived tab was restored.")
            let session = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
            XCTAssertTrue(session.isSavedChatLoaded, "Precondition: the chat loaded.")
            return session
        }

        /// Opens another window on the fixture's workspace for `body`, then closes it. The window shows the
        /// workspace as the fixture made it, or `later`, the same workspace with the changes made since.
        private func withSecondWindow(
            _ fixture: SavedTabFixture,
            opening later: WorkspaceModel? = nil,
            _ body: (WindowState) async throws -> Void
        ) async {
            let workspace = later ?? fixture.workspace
            let previous = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let second = WindowState()
            WindowStatesManager.shared.registerWindowState(second)
            GlobalSettingsStore.shared.setMCPAutoStart(previous, commit: false)
            await second.workspaceManager.awaitInitialized()
            second.workspaceManager.workspaces = [workspace]
            second.workspaceManager.activeWorkspace = workspace
            second.promptManager.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                workspace.composeTabs,
                activeComposeTabID: workspace.activeComposeTabID
            )
            do {
                try await body(second)
            } catch {
                XCTFail("Using the second window failed: \(error)")
            }
            second.beginClose()
            await second.tearDown()
            await second.workspaceFilesViewModel.stopFileWatchers()
            WindowStatesManager.shared.unregisterWindowState(second)
        }

        /// Opens the fixture's workspace, with the tabs archived since, in another window. The window
        /// reads an index that is rebuilt from the chats' files.
        private func withWindowAfterIndexRebuild(
            _ fixture: SavedTabFixture,
            _ body: (WindowState) async throws -> Void
        ) async throws {
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let folder = fixture.savedFileURL.deletingLastPathComponent()
            await AgentSessionDataService.shared.test_clearMetadataIndexCache(forAgentSessionsFolder: folder)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("AgentSessionIndex.json"))
            await withSecondWindow(fixture, opening: workspace) { second in
                await second.agentModeViewModel.handleWorkspaceSwitch(workspace)
                await second.agentModeViewModel.test_waitForSessionListCacheRefresh()
                try await body(second)
            }
        }

        private func clearArchive(in window: WindowState) async throws {
            let model = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let clear = try XCTUnwrap(model.clearArchiveConfirmation(for: model.sidebarListProjection(
                workspaceID: workspace.id, composeTabs: workspace.composeTabs, stashedTabs: workspace.stashedTabs,
                currentTabID: workspace.activeComposeTabID, sidebarSnapshot: model.ui.sessionSidebar.snapshot,
                archivedSessionsExpanded: true, showComposeTabsWithoutAgentSessions: true
            )))
            await model.performSidebarBulkAction(
                .delete, origin: .command, commandProgressPlacement: .archivedHeader, targets: clear.targets, promptManager: window.promptManager
            )
        }

        private struct HeldActivation {
            let session: AgentModeViewModel.TabSession
            let binding: AgentPersistentSessionBindingIdentity
            let producer: Task<Void, Never>
        }

        /// Activates the saved tab the way the workspace-switch handler does while the prompt shows no
        /// tab, then returns with that activation's persisted load held before preparation and the
        /// empty sidebar index refresh finished, so the refresh can't activate the tab again.
        private func activateTabFromWorkspaceSwitchAndHoldPreparation(
            _ fixture: SavedTabFixture
        ) async throws -> HeldActivation {
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            XCTAssertNil(fixture.prompt.activeComposeTabID, "Precondition: showing Agent Mode selected no tab.")

            let owner = viewModel.test_receiveWorkspaceSwitchNotification(fixture.workspace)
            await viewModel.test_handleWorkspaceSwitch(fixture.workspace, owner: owner)
            await fulfillment(of: [fixture.gate.firstEntry], timeout: Self.waitTimeout)
            return try await heldActivation(fixture)
        }

        /// Shows Agent Mode with the saved tab already selected, then returns with the tab's persisted
        /// load held before preparation.
        private func activateSelectedTabAndHoldPreparation(_ fixture: SavedTabFixture) async throws -> HeldActivation {
            XCTAssertEqual(fixture.prompt.activeComposeTabID, fixture.tabID, "Precondition: the prompt shows the tab.")
            fixture.viewModel.setAgentModeActive(true)
            await fulfillment(of: [fixture.gate.firstEntry], timeout: Self.waitTimeout)
            let held = try await heldActivation(fixture)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring, "Precondition: the pane shows loading.")
            return held
        }

        /// Connects or disconnects Claude Code in the window's settings, and returns once Agent Mode has
        /// handled it. No other provider counts as connected, except Codex if asked for.
        private func setClaudeCode(
            connected: Bool,
            codexIsConnected: Bool = false,
            in fixture: SavedTabFixture
        ) async throws {
            let viewModel = fixture.viewModel
            viewModel.test_agentAvailabilityContextOverride = .init(
                claudeCodeAvailable: connected,
                codexAvailable: codexIsConnected,
                openCodeAvailable: false
            )
            fixture.window.apiSettingsViewModel.isClaudeCodeConnected = connected
            try await waitUntil("Agent Mode sees Claude Code \(connected ? "connected" : "disconnected")") {
                viewModel.availableAgents.contains(.claudeCode) == connected
            }
        }

        /// Shows Agent Mode with the saved tab selected and its unreadable file, then returns once the
        /// load has failed. The gate is open afterward.
        private func activateSelectedTabAndFailLoad(_ fixture: SavedTabFixture) async throws -> HeldActivation {
            let held = try await activateSelectedTabAndHoldPreparation(fixture)
            fixture.gate.open()
            await waitForActivations(1, in: fixture, description: "the first load finishes")
            XCTAssertTrue(held.session.hasCurrentRestorationFailure, "Precondition: the load failed.")
            return held
        }

        private func heldActivation(_ fixture: SavedTabFixture) async throws -> HeldActivation {
            let viewModel = fixture.viewModel
            let session = try XCTUnwrap(viewModel.sessions[fixture.tabID], "Precondition: the activation created the tab's session.")
            let binding = try XCTUnwrap(session.persistentSessionBindingIdentity, "Precondition: the session is bound.")
            let producer = try XCTUnwrap(session.persistedLoadTask, "Precondition: the session's persisted load is running.")
            fixture.capturedProducer = producer
            await viewModel.test_waitForSessionListCacheRefresh()
            return HeldActivation(session: session, binding: binding, producer: producer)
        }

        /// Waits until the session's approval subscription has written the tab's starting value, so
        /// only the load can change the store afterwards. The subscription can still apply that
        /// value to the session later, so read the session with `waitForSessionAutoEdit`.
        private func waitForStartingApprovalSync(_ held: HeldActivation) async throws {
            try await waitUntil("the session's approval subscription is installed") {
                held.session.applyEditsApprovalSubscriptionID != nil
            }
        }

        /// The subscription applies the store's values to the session in the order the store took
        /// them. Once it has applied the latest one, the session matches the store.
        private func waitForSessionAutoEdit(
            _ held: HeldActivation,
            _ expected: Bool,
            _ description: String
        ) async throws {
            try await waitUntil(description) { held.session.autoEditEnabled == expected }
        }

        /// Waits until the fixture tab has finished `count` activations in total, including any that
        /// finished before the call, so a test can call it after the step that causes them.
        private func waitForActivations(_ count: Int, in fixture: SavedTabFixture, description: String) async {
            let finished = fixture.recorder.expectation(forCompletions: count, description: description)
            await fulfillment(of: [finished], timeout: Self.waitTimeout)
        }

        /// Puts the session under MCP control without the activation's wait for a load, which a
        /// test needs when the chat is loading or failed. It registers like a real activation.
        private func installMCPControl(on session: AgentModeViewModel.TabSession, sessionID: UUID) async {
            let registration = await AgentRunSessionStore.register(sessionID: sessionID)
            session.mcpControlContext = AgentModeViewModel.AgentMCPControlContext(
                sessionID: sessionID,
                activationID: UUID(),
                registration: registration,
                currentEpoch: nil,
                preparedEpoch: nil,
                pendingEpochTransition: nil,
                originatingConnectionID: nil,
                interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
                suppressUserNotifications: true,
                forceAutoEditEnabled: false,
                autoEditEnabledBeforeOverride: session.autoEditEnabled,
                taskLabelKind: nil
            )
        }

        private func cleanUpSessions(_ sessionIDs: [UUID], using service: AgentManageMCPToolService) async throws -> Value {
            try await service.execute(args: [
                "op": .string("cleanup_sessions"),
                "session_ids": .array(sessionIDs.map { .string($0.uuidString) })
            ])
        }

        private func makeAgentManageService(
            _ window: WindowState,
            cleanupDependencies: AgentManageMCPToolService.CleanupDependencies = .live,
            caller: AgentModeViewModel.TabSession? = nil
        ) -> AgentManageMCPToolService {
            AgentManageMCPToolService(
                toolName: MCPWindowToolName.agentManage,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: UUID(),
                        clientName: "agent-transcript-restoration-tests",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                requireSpawnAllowed: { _ in },
                callingAgent: { _ in
                    guard let caller, let sessionID = caller.activeAgentSessionID else { return nil }
                    return .init(tabID: caller.tabID, windowID: window.windowID, sessionID: sessionID)
                },
                bindCurrentRequestToTab: { _, _ in },
                restrictDiscoveryToRoleLabels: { _ in false },
                cleanupDependencies: cleanupDependencies
            )
        }

        private func makeAgentRunService(_ window: WindowState) -> AgentRunMCPToolService {
            AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: UUID(),
                        clientName: "agent-transcript-restoration-tests",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                callingAgent: { _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("startRun isn't used here")
                }
            )
        }

        private func makeAgentExploreService(
            _ window: WindowState,
            caller: AgentModeViewModel.TabSession
        ) -> AgentExploreMCPToolService {
            AgentExploreMCPToolService(
                toolName: MCPWindowToolName.agentExplore,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: UUID(),
                        clientName: "agent-transcript-restoration-tests",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                resolveSpawnSourceTabID: { _ in caller.tabID },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { _, _, _, _, _, _, _, _, _, _, _ in
                    throw MCPError.internalError("startRun isn't used here")
                }
            )
        }

        /// Makes the chat the finished child of an agent that runs in another tab of window 1. Returns that agent.
        private func makeFinishedChild(
            _ child: AgentModeViewModel.TabSession,
            of parentRole: AgentModelCatalog.TaskLabelKind,
            as role: AgentModelCatalog.TaskLabelKind,
            in fixture: SavedTabFixture
        ) async throws -> AgentModeViewModel.TabSession {
            let parent = fixture.viewModel.session(for: UUID())
            parent.testInstallPersistentSessionBinding(sessionID: UUID())
            let runs = try await [
                beginAgentRun(on: parent, status: .running, role: parentRole),
                beginAgentRun(on: child, status: .completed, preview: "The result", role: role)
            ]
            addTeardownBlock {
                for run in runs {
                    await AgentRunSessionStore.cleanup(registration: run)
                }
            }
            child.parentSessionID = parent.activeAgentSessionID
            child.isMCPOriginated = true
            child.runState = .completed
            child.isDirty = true
            await fixture.viewModel.flushSave(for: child.tabID)
            return parent
        }

        /// Lists a chat in the window's sidebar index under `name`, for `tabID`.
        private func indexSavedChat(
            _ sessionID: UUID,
            tabID: UUID,
            name: String,
            lastRunState: AgentSessionRunState? = nil,
            in viewModel: AgentModeViewModel
        ) {
            viewModel.upsertSessionIndex(
                sessionID: sessionID,
                tabID: tabID,
                name: name,
                lastUserMessageAt: nil,
                savedAt: Date(),
                lastRunStateRaw: lastRunState?.rawValue,
                itemCount: 1,
                agentKindRaw: nil,
                agentModelRaw: nil,
                agentReasoningEffortRaw: nil,
                autoEditEnabled: false
            )
        }

        /// Runs `work`, which must throw the MCP invalid-params error with exactly `message`.
        private func assertRefused(
            _ message: String,
            _ description: String,
            file: StaticString = #filePath,
            line: UInt = #line,
            _ work: () async throws -> Void
        ) async {
            do {
                try await work()
                XCTFail("\(description) was not refused.", file: file, line: line)
            } catch let MCPError.invalidParams(actual) {
                XCTAssertEqual(actual, message, description, file: file, line: line)
            } catch {
                XCTFail("\(description) failed with \(error) instead of the refusal.", file: file, line: line)
            }
        }

        /// Reads the chat's file back: it must hold the saved row under `name`, and the Auto Edit
        /// setting when one is given.
        private func assertFileHoldsSavedRow(
            _ fixture: SavedTabFixture,
            named name: String,
            autoEditEnabled: Bool? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(
                id: fixture.sessionID,
                for: fixture.workspace
            )
            let saved = try XCTUnwrap(loaded, "The chat's file can be read.", file: file, line: line)
            XCTAssertEqual(saved.name, name, file: file, line: line)
            if let autoEditEnabled {
                XCTAssertEqual(saved.autoEditEnabled, autoEditEnabled, file: file, line: line)
            }
            let transcript = try XCTUnwrap(saved.transcript, "The file holds a transcript.", file: file, line: line)
            XCTAssertEqual(AgentTranscriptIO.workingSourceItems(from: transcript).map(\.id), [fixture.savedRowID], file: file, line: line)
        }

        private func assertSavedTranscriptPublished(
            _ fixture: SavedTabFixture,
            _ held: HeldActivation,
            expectedLoadCount: Int = 1,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let savedRowIDs = [fixture.savedRowID]

            XCTAssertEqual(fixture.prompt.activeComposeTabID, tabID, file: file, line: line)
            XCTAssertEqual(viewModel.currentTabID, tabID, file: file, line: line)
            XCTAssertTrue(viewModel.sessions[tabID] === held.session, "The selection replaced the session.", file: file, line: line)
            XCTAssertEqual(held.session.persistentSessionBindingIdentity, held.binding, file: file, line: line)

            let presentation = viewModel.activeTranscriptPresentation
            XCTAssertEqual(presentation.workingRows.map(\.id), savedRowIDs, file: file, line: line)
            XCTAssertEqual(presentation.visibleRows.map(\.id), savedRowIDs, file: file, line: line)
            XCTAssertEqual(presentation.tabID, tabID, file: file, line: line)
            XCTAssertTrue(presentation.bindingsHydrated, file: file, line: line)
            XCTAssertEqual(presentation.hydratedPersistentBinding, held.binding, file: file, line: line)
            XCTAssertNil(viewModel.activeSessionLoadInProgressTabID, file: file, line: line)
            XCTAssertFalse(viewModel.workspaceSwitchInFlight, file: file, line: line)

            let transcriptUI = viewModel.ui.transcript.snapshot
            XCTAssertTrue(transcriptUI.isHydrated, file: file, line: line)
            XCTAssertEqual(transcriptUI.currentTabID, tabID, file: file, line: line)
            XCTAssertEqual(transcriptUI.panePresentation, .transcript, file: file, line: line)
            XCTAssertEqual(transcriptUI.presentation.workingRows.map(\.id), savedRowIDs, file: file, line: line)
            XCTAssertEqual(transcriptUI.presentation.visibleRows.map(\.id), savedRowIDs, file: file, line: line)
            XCTAssertNil(transcriptUI.activeSessionLoadInProgressTabID, file: file, line: line)

            XCTAssertEqual(
                fixture.gate.entryCount,
                expectedLoadCount,
                "The saved session was loaded from disk a different number of times.",
                file: file,
                line: line
            )
            XCTAssertNil(held.session.persistedLoadTask, file: file, line: line)
        }

        // MARK: - Fixture

        /// Sets the global Auto Edit default a new tab starts from, and restores the stored value after.
        private func withGlobalAutoEditDefault(_ enabled: Bool, _ body: () async throws -> Void) async throws {
            let defaultsKey = "agentModeAutoEditEnabled"
            let previous = UserDefaults.standard.object(forKey: defaultsKey)
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
            defer {
                if let previous {
                    UserDefaults.standard.set(previous, forKey: defaultsKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: defaultsKey)
                }
            }
            try await body()
        }

        /// The app also remembers picks for new chats, in preferences that every test run on this Mac
        /// shares. This puts them back after the test.
        private func restoreRememberedPicksAfterTest() {
            let keys = [
                "agentMode.lastUsedAgent", "agentMode.lastUsedModelsByAgent",
                "codexAgent.reasoning.lastUsedEffort", "codexAgent.reasoning.lastUsedEffortByModelSlug",
                "claudeCodeEffortLevel", "claudeCodeEffortLevelsByModelSlug"
            ]
            let values = keys.map { UserDefaults.standard.object(forKey: $0) }
            addTeardownBlock {
                zip(keys, values).forEach { UserDefaults.standard.set($1, forKey: $0) }
            }
        }

        /// A view model without a window, so a Codex chat starts no model polling. It saves chats to a
        /// temporary workspace.
        private func withLightViewModel(
            _ body: (_ viewModel: AgentModeViewModel, _ workspace: WorkspaceModel) async throws -> Void
        ) async throws {
            let suiteName = "AgentTranscriptRestorationBindingTests-\(UUID().uuidString)"
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            restoreRememberedPicksAfterTest()
            defer {
                preferences.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: folder)
            }
            var workspace = WorkspaceModel(name: "Light", repoPaths: [])
            workspace.customStoragePath = folder
            let viewModel = AgentModeViewModel(
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("No run starts here.") },
                testProviderPreferencesDefaults: preferences
            )
            viewModel.test_setPersistenceWorkspace(workspace)
            viewModel.test_agentAvailabilityContextOverride = .init(cursorAvailable: true)
            defer { viewModel.test_setCurrentTabIDOverride(nil) }
            try await body(viewModel, workspace)
        }

        /// Shows a new chat with this selection. It has no file until it's saved.
        private func showChat(
            in viewModel: AgentModeViewModel,
            agent: AgentProviderKind,
            model: String,
            effort: String?
        ) -> AgentModeViewModel.TabSession {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = agent
            session.selectedModelRaw = model
            session.selectedReasoningEffortRaw = effort
            viewModel.test_installLiveSession(session)
            _ = viewModel.test_installPersistentSessionBinding(sessionID: UUID(), on: session)
            viewModel.test_setCurrentTabIDOverride(session.tabID)
            viewModel.applySessionToBindings(session)
            return session
        }

        private func withSavedTabFixture(
            savedFile: SavedFile = .oneRow,
            selectsTab: Bool = false,
            savedUnderPreviousName: Bool = false,
            linksTab: Bool = true,
            savedAutoEditEnabled: Bool = false,
            savedCursorEffort: ACPModelParameterSelection? = nil,
            savedSelection: SavedSelection? = nil,
            _ body: (SavedTabFixture) async throws -> Void
        ) async throws {
            let fixture = try await makeSavedTabFixture(
                savedFile: savedFile,
                selectsTab: selectsTab,
                savedUnderPreviousName: savedUnderPreviousName,
                linksTab: linksTab,
                savedAutoEditEnabled: savedAutoEditEnabled,
                savedCursorEffort: savedCursorEffort,
                savedSelection: savedSelection
            )
            var bodyError: Error?
            do {
                try await body(fixture)
            } catch {
                bodyError = error
            }
            await tearDownSavedTabFixture(fixture)
            if let bodyError {
                throw bodyError
            }
        }

        /// Builds a real window whose workspace has one compose tab bound to a saved Agent session,
        /// with Agent Mode hidden and both DEBUG hooks installed. The prompt shows a tab only when
        /// `selectsTab` is true. `savedFile` decides what the session's file holds when the tab loads.
        /// With `linksTab` false the tab doesn't name the session, though the session still names the tab.
        private func makeSavedTabFixture(
            savedFile: SavedFile,
            selectsTab: Bool,
            savedUnderPreviousName: Bool,
            linksTab: Bool,
            savedAutoEditEnabled: Bool,
            savedCursorEffort: ACPModelParameterSelection?,
            savedSelection: SavedSelection?
        ) async throws -> SavedTabFixture {
            let rootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentTranscriptRestorationBindingTests-\(UUID().uuidString)", isDirectory: true)
            let repoURL = rootURL.appendingPathComponent("repo", isDirectory: true)
            let agentWorkspacesURL = rootURL.appendingPathComponent("AgentWorkspaces", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: agentWorkspacesURL, withIntermediateDirectories: true)
            } catch {
                try? FileManager.default.removeItem(at: rootURL)
                throw error
            }

            let dataService = AgentSessionDataService.shared
            let displacedWorkspaceRootOverride = await dataService.test_workspaceRootOverride()
            await dataService.test_setWorkspaceRootOverride(agentWorkspacesURL)

            let previousMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            // Loading the stored settings would reset the provider connections that a test sets.
            let window = WindowState(codexModelPollingService: .shared, loadStoredAPISettingsDataOnInit: false)
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousMCPAutoStart, commit: false)

            do {
                let manager = window.workspaceManager
                let viewModel = window.agentModeViewModel
                await manager.awaitInitialized()

                let created = manager.createWorkspace(
                    name: "Restoration Bindings",
                    repoPaths: [repoURL.path],
                    ephemeral: true
                )
                await manager.switchWorkspace(to: created, saveState: false, reason: "agentTranscriptRestorationBindingTests")
                try await waitUntil("Agent Mode handles the fixture's workspace switch") {
                    !viewModel.hasPendingWorkspaceSwitchDiscard
                }
                await viewModel.test_waitForSessionListCacheRefresh()

                let tabID = UUID()
                let sessionID = UUID()
                let index = try XCTUnwrap(manager.workspaces.firstIndex(where: { $0.id == created.id }))
                manager.workspaces[index].composeTabs = [
                    ComposeTabState(id: tabID, name: "Saved", activeAgentSessionID: linksTab ? sessionID : nil)
                ]
                manager.workspaces[index].activeComposeTabID = tabID
                // The switch handler activates the tab named by the workspace value it receives, so
                // the fixture keeps the value that contains the saved tab.
                let workspace = manager.workspaces[index]
                window.promptManager.setCurrentComposeTabsForAgentAdmissionRecoveryTesting(
                    workspace.composeTabs,
                    activeComposeTabID: selectsTab ? tabID : nil
                )
                viewModel.test_setSidebarIndexBuilders(
                    prioritized: { _ in
                        AgentSessionSidebarBuildResult(entriesBySessionID: [:], preferredSessionIDByTabID: [:])
                    },
                    stream: { _, _ in
                        AsyncThrowingStream { $0.finish() }
                    }
                )

                let savedRow = AgentChatItem(
                    id: UUID(),
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                    kind: .user,
                    text: "RP1526 saved transcript"
                )
                let savedSession = AgentSession(
                    id: sessionID,
                    workspaceID: workspace.id,
                    composeTabID: tabID,
                    name: "Saved session",
                    agentKind: savedSelection?.agent.rawValue ?? savedCursorEffort.map { _ in AgentProviderKind.cursor.rawValue },
                    agentModel: savedSelection?.modelRaw ?? savedCursorEffort?.baseModelRaw,
                    agentReasoningEffort: savedSelection?.effortRaw,
                    acpModelParameterSelections: savedCursorEffort.map { [$0] } ?? [],
                    lastRunState: AgentSessionRunState.completed.rawValue,
                    autoEditEnabled: savedAutoEditEnabled
                ).withItems(savedFile == .empty ? [] : [savedRow])
                var storage = workspace
                if savedUnderPreviousName {
                    storage.name = "Previous"
                }
                let savedFileURL = try await dataService.saveAgentSession(savedSession, for: storage)
                let savedFileBytes = try Data(contentsOf: savedFileURL)
                switch savedFile {
                case .oneRow, .empty, .unsearchable:
                    break
                case .missing:
                    try FileManager.default.removeItem(at: savedFileURL)
                case .unreadable:
                    try Self.unreadableFileBytes.write(to: savedFileURL)
                }

                let fixture = SavedTabFixture(
                    window: window,
                    rootURL: rootURL,
                    displacedWorkspaceRootOverride: displacedWorkspaceRootOverride,
                    workspace: workspace,
                    tabID: tabID,
                    sessionID: sessionID,
                    savedRowID: savedRow.id,
                    savedFileURL: savedFileURL,
                    savedFileBytes: savedFileBytes
                )
                let gate = fixture.gate
                let recorder = fixture.recorder
                viewModel.test_beforePersistedHydrationPrepare = { _ in
                    await gate.enterAndWait()
                }
                viewModel.test_afterTabActivationContinuation = { tabID, generation in
                    recorder.record(tabID: tabID, generation: generation)
                }
                return fixture
            } catch {
                window.beginClose()
                await window.tearDown()
                await window.workspaceFilesViewModel.stopFileWatchers()
                WindowStatesManager.shared.unregisterWindowState(window)
                await dataService.test_setWorkspaceRootOverride(displacedWorkspaceRootOverride)
                try? FileManager.default.removeItem(at: rootURL)
                throw error
            }
        }

        /// Runs after success, a failed assertion, a thrown error, or cancellation. Each step reports
        /// its own failure with `XCTFail`, so cleanup never replaces the test's first failure.
        private func tearDownSavedTabFixture(_ fixture: SavedTabFixture) async {
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let dataService = AgentSessionDataService.shared

            // A held caller ignores cancellation, so opening the gate is what releases a held load.
            fixture.gate.open()
            if let producer = fixture.capturedProducer ?? viewModel.sessions[tabID]?.persistedLoadTask {
                producer.cancel()
                await producer.value
            }
            await cleanupStep("the tab's persisted load task clears") {
                try await self.waitUntil("the tab's persisted load task clears") {
                    viewModel.sessions[tabID]?.persistedLoadTask == nil
                }
            }
            // An unlinked tab never starts a load of its own. The loads the gate counts for it belong
            // to other tabs, such as the one a resume creates, and have no activation of this tab.
            let tabIsLinked = fixture.workspace.composeTabs.contains { $0.id == tabID && $0.activeAgentSessionID != nil }
            if fixture.gate.entryCount > 0, tabIsLinked {
                await cleanupStep("the activation that started the load finishes") {
                    try await self.waitUntil("the activation that started the load finishes") {
                        !fixture.recorder.generations.isEmpty
                    }
                }
            }
            await viewModel.test_waitForSessionListCacheRefresh()
            await cleanupStep("workspace-switch background cleanup drains") {
                try await viewModel.test_drainWorkspaceSwitchBackgroundCleanup()
            }
            viewModel.test_beforePersistedHydrationPrepare = nil
            viewModel.test_afterTabActivationContinuation = nil

            fixture.window.beginClose()
            await fixture.window.tearDown()
            await fixture.window.workspaceFilesViewModel.stopFileWatchers()
            WindowStatesManager.shared.unregisterWindowState(fixture.window)
            await dataService.test_clearMetadataIndexCache(
                forAgentSessionsFolder: fixture.savedFileURL.deletingLastPathComponent()
            )
            await dataService.test_setWorkspaceRootOverride(fixture.displacedWorkspaceRootOverride)
            await cleanupStep("the temporary directory is removed") {
                try FileManager.default.removeItem(at: fixture.rootURL)
            }
        }

        private func cleanupStep(_ description: String, _ work: () async throws -> Void) async {
            do {
                try await work()
            } catch {
                XCTFail("Cleanup failed: \(description): \(error)")
            }
        }

        /// Registers a run on the chat as `agent_run` does. Its caller sees this state first.
        private func beginAgentRun(
            on session: AgentModeViewModel.TabSession,
            status: AgentRunMCPSnapshot.Status,
            preview: String? = nil,
            role: AgentModelCatalog.TaskLabelKind? = nil
        ) async throws -> AgentRunSessionStore.Registration {
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let registration = await AgentRunSessionStore.register(sessionID: sessionID)
            let activationID = UUID()
            let began = await AgentRunSessionStore.beginEpoch(
                registration: registration, activationID: activationID, expectedCurrentEpoch: nil, transitionKind: .initial,
                seedSnapshot: AgentRunMCPSnapshot(
                    sessionID: sessionID, tabID: session.tabID, sessionName: "Saved", agentRaw: nil, agentDisplayName: nil,
                    modelRaw: nil, reasoningEffortRaw: nil, modelParameterSelections: [], status: status, statusText: nil,
                    latestAssistantPreview: preview, interaction: nil, transcriptItemCount: 1, updatedAt: Date(),
                    parentSessionID: nil, failureReason: nil, worktreeBindings: [], activeWorktreeMerges: []
                )
            )
            guard case let .accepted(epoch) = began else { throw WaitTimeout(description: "The run didn't begin: \(began)") }
            session.mcpControlContext = AgentModeViewModel.AgentMCPControlContext(
                sessionID: sessionID, activationID: activationID, registration: registration, currentEpoch: epoch,
                preparedEpoch: nil, pendingEpochTransition: nil, originatingConnectionID: nil,
                interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false,
                autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: role
            )
            return registration
        }

        private func waitUntil(_ description: String, condition: () async -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(Self.waitTimeout))
            while await !condition() {
                guard clock.now < deadline else {
                    throw WaitTimeout(description: description)
                }
                await Task.yield()
            }
        }

        private struct WaitTimeout: Error, CustomStringConvertible {
            let description: String
        }
    }

    /// What the session file of the saved tab holds when the tab loads it.
    private enum SavedFile {
        /// A saved chat with one user row.
        case oneRow
        /// A saved chat with no messages.
        case empty
        /// No file: the tab is linked to a session that was never saved, or whose file is gone.
        case missing
        /// A file that can't be decoded. The fixture saves the readable bytes in `savedFileBytes`,
        /// and a test can write them back to repair the file.
        case unreadable
        /// A readable file whose folder the test makes unsearchable, so looking the file up fails.
        case unsearchable
    }

    @MainActor
    private final class SavedTabFixture {
        let window: WindowState
        let rootURL: URL
        let displacedWorkspaceRootOverride: URL?
        let workspace: WorkspaceModel
        let tabID: UUID
        let sessionID: UUID
        let savedRowID: UUID
        let savedFileURL: URL
        /// The file's bytes as saved with one row, before `SavedFile` removed or replaced them.
        let savedFileBytes: Data
        let gate = PreparationGate()
        let recorder: ActivationCompletionRecorder
        let panes: PaneRecorder
        var capturedProducer: Task<Void, Never>?

        var prompt: PromptViewModel {
            window.promptManager
        }

        var viewModel: AgentModeViewModel {
            window.agentModeViewModel
        }

        init(
            window: WindowState,
            rootURL: URL,
            displacedWorkspaceRootOverride: URL?,
            workspace: WorkspaceModel,
            tabID: UUID,
            sessionID: UUID,
            savedRowID: UUID,
            savedFileURL: URL,
            savedFileBytes: Data
        ) {
            self.window = window
            self.rootURL = rootURL
            self.displacedWorkspaceRootOverride = displacedWorkspaceRootOverride
            self.workspace = workspace
            self.tabID = tabID
            self.sessionID = sessionID
            recorder = ActivationCompletionRecorder(tabID: tabID)
            panes = PaneRecorder(window.agentModeViewModel)
            self.savedRowID = savedRowID
            self.savedFileURL = savedFileURL
            self.savedFileBytes = savedFileBytes
        }
    }

    /// Holds persisted-load preparation until the test opens it and counts every preparation that
    /// starts. Opening releases every held caller, and the gate stays open until a test closes it.
    @MainActor
    private final class PreparationGate {
        let firstEntry: XCTestExpectation
        private(set) var entryCount = 0
        private var isOpen = false
        private var heldCallers: [CheckedContinuation<Void, Never>] = []

        init() {
            firstEntry = XCTestExpectation(description: "a persisted session load reaches preparation")
            firstEntry.assertForOverFulfill = false
        }

        func enterAndWait() async {
            entryCount += 1
            firstEntry.fulfill()
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                heldCallers.append(continuation)
            }
        }

        /// Holds the preparations that start from now on.
        func close() {
            isOpen = false
        }

        func open() {
            isOpen = true
            let callers = heldCallers
            heldCallers.removeAll()
            callers.forEach { $0.resume() }
        }
    }

    /// Records finished activations of the fixture tab and supports one pending count expectation.
    /// It never starts an activation.
    @MainActor
    private final class ActivationCompletionRecorder {
        private let tabID: UUID
        private(set) var generations: [Int] = []
        private var pending: (count: Int, expectation: XCTestExpectation)?

        init(tabID: UUID) {
            self.tabID = tabID
        }

        func record(tabID: UUID, generation: Int) {
            guard tabID == self.tabID else { return }
            generations.append(generation)
            if let pending, generations.count >= pending.count {
                self.pending = nil
                pending.expectation.fulfill()
            }
        }

        func expectation(forCompletions count: Int, description: String) -> XCTestExpectation {
            let expectation = XCTestExpectation(description: description)
            if generations.count >= count {
                expectation.fulfill()
            } else {
                pending = (count: count, expectation: expectation)
            }
            return expectation
        }
    }

    /// Records the tab and pane of every transcript snapshot the store publishes, including
    /// snapshots for no tab. The store drops equal snapshots, so every change of pane is recorded.
    @MainActor
    private final class PaneRecorder {
        struct Entry {
            let tabID: UUID?
            let pane: AgentTranscriptPanePresentation
            /// Whether a workspace switch was pending when the snapshot was published.
            let isWorkspaceSwitchPending: Bool
        }

        private(set) var entries: [Entry] = []
        private var cancellable: AnyCancellable?

        init(_ viewModel: AgentModeViewModel) {
            cancellable = viewModel.ui.transcript.$snapshot.sink { [weak self, weak viewModel] snapshot in
                MainActor.assumeIsolated {
                    let isWorkspaceSwitchPending = viewModel?.hasPendingWorkspaceSwitchDiscard == true
                        || viewModel?.workspaceManager?.isSwitchingWorkspace == true
                    self?.entries.append(Entry(
                        tabID: snapshot.currentTabID,
                        pane: snapshot.panePresentation,
                        isWorkspaceSwitchPending: isWorkspaceSwitchPending
                    ))
                }
            }
        }

        /// The panes published for `tabID`, in order, with consecutive repeats collapsed.
        func panes(for tabID: UUID?) -> [AgentTranscriptPanePresentation] {
            entries.filter { $0.tabID == tabID }.map(\.pane).reduce(into: []) { panes, pane in
                if panes.last != pane {
                    panes.append(pane)
                }
            }
        }
    }
#endif
