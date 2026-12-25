import Foundation
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

final class AIModelPreferenceRegressionTests: XCTestCase {
    @MainActor
    func testPlanningDropdownInvalidStateMatrixDoesNotDisplayFirstAvailableModel() {
        let availableModels: [AIModel] = [.codexCustom(name: "gpt-5.5-low")]
        let rows = [
            (rawValue: "", expectedDisplayName: "Select an Oracle model"),
            (rawValue: "legacy-oracle-model", expectedDisplayName: "Invalid Oracle model")
        ]

        for row in rows {
            let displayName = AIModelDropdown.displayName(
                forRawValue: row.rawValue,
                destinationID: "planningModel",
                availableModels: availableModels,
                customOpenRouterModels: []
            )

            XCTAssertEqual(displayName, row.expectedDisplayName, row.rawValue)
            XCTAssertNotEqual(displayName, availableModels[0].displayName, row.rawValue)
        }
    }

    @MainActor
    func testNonPlanningDropdownRetainsFirstAvailableFallbackForInvalidRaw() {
        let availableModels: [AIModel] = [.codexCustom(name: "gpt-5.5-low")]

        let displayName = AIModelDropdown.displayName(
            forRawValue: "legacy-chat-model",
            destinationID: "chatModel",
            availableModels: availableModels,
            customOpenRouterModels: []
        )

        XCTAssertEqual(displayName, availableModels[0].displayName)
    }

    @MainActor
    func testSettingsSyncClearsStaleModelRawWhenPersistedValueIsEmptyOrMissing() {
        XCTAssertEqual(
            PromptViewModel.modelRawAfterSettingsSync(currentRaw: "stale-planning", persistedRaw: ""),
            ""
        )
        XCTAssertEqual(
            PromptViewModel.modelRawAfterSettingsSync(currentRaw: "stale-preferred", persistedRaw: nil),
            ""
        )
        XCTAssertEqual(
            PromptViewModel.modelRawAfterSettingsSync(currentRaw: "stale", persistedRaw: "gpt-5.5-low"),
            "gpt-5.5-low"
        )
    }

    func testStrictOraclePlanningResolutionRejectsEmptyInvalidAndUnavailableRaw() {
        let empty = PromptViewModel.mcpOraclePlanningModelResolution(rawValue: "", isModelAvailable: { _ in true })
        XCTAssertEqual(empty, .unconfigured)
        XCTAssertEqual(
            PromptViewModel.mcpOraclePlanningModelErrorMessage(for: empty),
            "MCP Oracle model is not configured. Select an Oracle model in the Models settings before using ask_oracle."
        )

        let invalid = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: "legacy-oracle-model",
            isModelAvailable: { _ in true }
        )
        XCTAssertEqual(invalid, .invalid(rawValue: "legacy-oracle-model"))
        XCTAssertEqual(
            PromptViewModel.mcpOraclePlanningModelErrorMessage(for: invalid),
            "MCP Oracle model raw value 'legacy-oracle-model' is invalid. Select a valid Oracle model in the Models settings before using ask_oracle."
        )

        // An older or imported setting can hold Persistent, which only one chat may choose.
        let persistent = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: "codex_custom_gpt-6.3-astra-persistent",
            isModelAvailable: { _ in true }
        )
        XCTAssertEqual(persistent, .invalid(rawValue: "codex_custom_gpt-6.3-astra-persistent"))

        let unavailableModel = AIModel.codexCustom(name: "gpt-5.5-low")
        let unavailable = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: unavailableModel.rawValue,
            isModelAvailable: { _ in false }
        )
        XCTAssertEqual(unavailable, .unavailable(unavailableModel))
        XCTAssertEqual(
            PromptViewModel.mcpOraclePlanningModelErrorMessage(for: unavailable),
            "MCP oracle model '\(unavailableModel.displayName)' is not available."
        )
    }

    func testStrictOraclePlanningResolutionReturnsConfiguredModelOnlyWhenRawParsesAndIsAvailable() {
        let configuredModel = AIModel.codexCustom(name: "gpt-5.5-low")
        let resolved = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: "  \(configuredModel.rawValue)  ",
            isModelAvailable: { model in model == configuredModel }
        )
        XCTAssertEqual(resolved, .configured(configuredModel))
    }

    // MARK: - Oracle reset-on-restart regression

    //
    // Reproduces the durable "Oracle resets to nothing after restart" bug: when the
    // sync-chat-with-Oracle toggle is on, a blank built-in-chat (preferredCompose) write
    // — produced by the transient fallback in PromptViewModel.validatePreferredModel when
    // the model list is unhydrated — is mirrored into the GLOBAL Oracle planningModel and
    // eagerly persisted. planningModel is deliberately never auto-healed, so the blank
    // survives relaunch.

    @MainActor
    private func makeIsolatedStore(_ fileURL: URL) throws -> GlobalSettingsStore {
        let suiteName = "AIModelPreferenceRegressionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: fileURL))
    }

    @MainActor
    func testEmptyChatModelDoesNotBlankOracleAcrossRelaunchWhenSyncOn() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleResetRepro.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let fileURL = temp.appendingPathComponent("Settings/globalSettings.json")

        let store = try makeIsolatedStore(fileURL)
        let model = AIModel.codexCustom(name: "gpt-5.5-high").rawValue

        // User has the same model for Oracle and Chat with sync on.
        store.setPlanningModelRaw(model, commit: true)
        store.setPreferredComposeModelRaw(model, commit: true)
        store.setSyncChatModelWithOracle(true)
        XCTAssertEqual(store.planningModelRaw(), model)
        XCTAssertEqual(store.preferredComposeModelRaw(), model)
        XCTAssertTrue(store.syncChatModelWithOracle())

        // Transient blank of the chat model (diffCapableFallbackRaw's empty result) routes
        // through here with honorSync=true while sync is on.
        store.setPreferredComposeModelRaw("", commit: true, honorSync: true)

        XCTAssertEqual(
            store.planningModelRaw(), model,
            "A blank chat model must not blank the Oracle planning model (Oracle is never auto-healed)"
        )

        // Whitespace-only is blank too — raw values can arrive from the MCP/app_settings API.
        store.setPreferredComposeModelRaw("   ", commit: true, honorSync: true)
        XCTAssertEqual(
            store.planningModelRaw(), model,
            "A whitespace-only chat model must not blank the Oracle either"
        )

        // Relaunch: a fresh store reading the same on-disk document must still have the Oracle.
        let reloaded = try makeIsolatedStore(fileURL)
        XCTAssertEqual(
            reloaded.planningModelRaw(), model,
            "Oracle planning model must survive relaunch"
        )
    }

    @MainActor
    func testRealChatModelStillMirrorsIntoOracleWhenSyncOn() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleMirrorKept.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let fileURL = temp.appendingPathComponent("Settings/globalSettings.json")

        let store = try makeIsolatedStore(fileURL)
        let model = AIModel.codexCustom(name: "gpt-5.5-high").rawValue
        let newModel = AIModel.codexCustom(name: "gpt-5.5-low").rawValue

        store.setPlanningModelRaw(model, commit: true)
        store.setPreferredComposeModelRaw(model, commit: true)
        store.setSyncChatModelWithOracle(true)
        XCTAssertTrue(store.syncChatModelWithOracle())

        // A real (non-empty) chat model selection must still mirror into the Oracle when sync is on.
        store.setPreferredComposeModelRaw(newModel, commit: true, honorSync: true)
        XCTAssertEqual(store.planningModelRaw(), newModel)
    }

    #if DEBUG
        /// A model whose effort is scoped to one chat stays with the saved chat that restored it. A
        /// chat created in the background takes the configured model and leaves the visible one alone.
        /// New Chat in the same tab saves the outgoing chat with its own model, and switching to a tab
        /// without a chat starts a blank chat on the configured model, which is also the model a
        /// Context Builder follow-up uses. Another provider's model with such a name is copied. A
        /// saved chat model that already holds such an effort is replaced in use, but not in settings.
        @MainActor
        func testRestoredPersistentChatModelStaysWithItsChat() async throws {
            let discovery = CodexDiscoveryTestState.capture()
            defer { discovery.restore() }
            CodexDiscoveryTestState.setDiscoveredModels([CodexDiscoveryTestState.remoteModel(
                "gpt-6.3-astra",
                efforts: ["low", "high", "persistent"],
                defaultEffort: "low",
                isDefault: true
            )])
            let storageRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("AIModelPreferenceRegressionTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            // Teardown blocks run last-registered first: drain autosaves, reset the override, then delete.
            addTeardownBlock { try? FileManager.default.removeItem(at: storageRoot) }
            await ChatDataService.test_setWorkspaceRootOverride(storageRoot)
            addTeardownBlock { await ChatDataService.test_setWorkspaceRootOverride(nil) }
            let settings = GlobalSettingsStore.shared
            let previousCompose = settings.preferredComposeModelRaw()
            let previousPlanning = settings.planningModelRaw()
            let previousAutoStart = settings.mcpAutoStart()
            settings.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            settings.setMCPAutoStart(previousAutoStart, commit: false)
            WindowStatesManager.shared.registerWindowState(window)
            await window.workspaceManager.awaitInitialized()
            let workspace = window.workspaceManager.createWorkspace(
                name: "Persistent chat model",
                repoPaths: [storageRoot.path],
                ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "persistentChatModel")
            let workspaceID = try XCTUnwrap(window.workspaceManager.activeWorkspace?.id)
            addTeardownBlock { @MainActor in await window.oracleViewModel.drainTrackedAutosaves(for: workspaceID) }
            defer {
                window.beginClose()
                WindowStatesManager.shared.unregisterWindowState(window)
                settings.setPreferredComposeModelRaw(previousCompose, commit: false)
                settings.setPlanningModelRaw(previousPlanning, commit: false)
            }
            var tabIDs: [UUID] = []
            for name in ["Saved chat", "No chat", "Background"] {
                let tab = await window.promptManager.createBackgroundComposeTab(strategy: .blank, name: name)
                try tabIDs.append(XCTUnwrap(tab).id)
            }
            let prompt = window.promptManager
            let oracle = window.oracleViewModel
            await prompt.switchComposeTab(tabIDs[0])
            let configured = AIModel.codexCustom(name: "gpt-6.3-astra-high").rawValue
            let persistent = AIModel.codexCustom(name: "gpt-6.3-astra-persistent").rawValue
            prompt.preferredModel = configured
            let savedChat = ChatSession(
                workspaceID: workspaceID,
                composeTabID: tabIDs[0],
                name: "Saved Persistent chat",
                messages: [StoredMessage(isUser: true, rawText: "Keep going for a day")],
                preferredAIModel: persistent
            )
            oracle.sessions.append(savedChat)
            await oracle.switchToSession(savedChat.id)
            XCTAssertEqual(prompt.preferredModel, persistent)

            let backgroundID = await oracle.startNewChatSession(
                tabID: tabIDs[2],
                activateInUI: false,
                setActiveForTab: false
            )
            XCTAssertEqual(oracle.sessions.first { $0.id == backgroundID }?.preferredAIModel, configured)
            XCTAssertEqual(prompt.preferredModel, persistent, "a background chat leaves the visible model alone")
            XCTAssertEqual(prompt.newChatAIModel.rawValue, configured, "a background follow-up's model")

            // Its own name keeps it from reusing the blank chat the first tab switch created, so the
            // outgoing chat is autosaved first.
            await oracle.startNewChatSession(name: "Next chat")
            let newChat = try XCTUnwrap(oracle.currentSession)
            XCTAssertNotEqual(newChat.id, savedChat.id)
            XCTAssertEqual(newChat.preferredAIModel, configured)
            XCTAssertEqual(prompt.preferredModel, configured)
            await oracle.drainTrackedAutosaves(for: workspaceID)
            XCTAssertEqual(
                oracle.sessions.first { $0.id == savedChat.id }?.preferredAIModel,
                persistent,
                "the saved chat keeps its own model"
            )

            await oracle.switchToSession(savedChat.id)
            XCTAssertEqual(prompt.preferredModel, persistent, "going back restores the saved chat's model")
            await prompt.switchComposeTab(tabIDs[1])
            await oracle.ensureActiveSessionForCurrentTab()
            let blankChat = try XCTUnwrap(oracle.currentSession)
            XCTAssertEqual(blankChat.composeTabID, tabIDs[1])
            XCTAssertEqual(blankChat.preferredAIModel, configured)
            XCTAssertEqual(prompt.preferredModel, configured)

            let otherProviderRaw = "openrouter_custom_acme/reasoner-persistent"
            XCTAssertEqual(prompt.newChatModelRaw(copying: otherProviderRaw), otherProviderRaw)

            // What a setting saved by an earlier build, or an imported one, does.
            settings.setPreferredComposeModelRaw(persistent, commit: false)
            prompt.refreshModelSelectionState()
            XCTAssertNotEqual(prompt.preferredModel, persistent)
            XCTAssertNotEqual(prompt.newChatModelRaw(copying: persistent), persistent)
            XCTAssertEqual(settings.preferredComposeModelRaw(), persistent, "the setting stays as it is")
        }
    #endif

    // MARK: - Restricted model fallback

    @MainActor
    func testContextBuilderFallbackDoesNotCopyRestrictedComposePin() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderRestrictedFallback.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: temp) }
        let store = try makeIsolatedStore(temp.appendingPathComponent("Settings/globalSettings.json"))

        // The user explicitly pinned restricted Mythos as the compose model.
        let mythosCompose = AIModel.claudeCodeModel(specifier: "claude-mythos-5-1:max").rawValue
        store.setPreferredComposeModelRaw(mythosCompose, commit: true)

        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let aiQueriesService = AIQueriesService(keyManager: keyManager)
        let apiSettings = APISettingsViewModel(
            aiQueriesService: aiQueriesService,
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        // Every available model is restricted, so no priority or unlisted pick is eligible.
        apiSettings.test_setAvailableModels([
            .claudeMythos51,
            .claudeCodeModel(specifier: "claude-mythos-5-1"),
            .claudeCodeModel(specifier: "claude-mythos-5-1:max")
        ])
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(),
            aiQueriesService: aiQueriesService,
            apiSettingsViewModel: apiSettings,
            windowID: -1311,
            settingsManager: store
        )

        // An unusable Context Builder selection (no OpenAI key) falls back automatically.
        prompt.contextBuilderModelName = AIModel.gpt61SolHigh.rawValue
        prompt.refreshModelSelectionState()

        XCTAssertEqual(prompt.contextBuilderModelName, "", "Context Builder must not inherit a restricted compose pin")
        XCTAssertEqual(prompt.preferredModel, mythosCompose, "The explicit compose pin is preserved")
        XCTAssertEqual(store.preferredComposeModelRaw(), mythosCompose)

        // Control: an explicit, preservable Context Builder pin on Mythos is left alone.
        let mythosContextBuilder = AIModel.claudeCodeModel(specifier: "claude-mythos-5-1:high").rawValue
        prompt.contextBuilderModelName = mythosContextBuilder
        prompt.refreshModelSelectionState()
        XCTAssertEqual(prompt.contextBuilderModelName, mythosContextBuilder)
        XCTAssertEqual(prompt.preferredModel, mythosCompose)

        // A compose raw that no longer resolves to a known model is still copied as before.
        let unresolvableCompose = "legacy-compose-model"
        XCTAssertNil(AIModel.fromModelName(unresolvableCompose))
        store.setPreferredComposeModelRaw(unresolvableCompose, commit: true)
        prompt.contextBuilderModelName = AIModel.gpt61SolHigh.rawValue
        prompt.refreshModelSelectionState()
        XCTAssertEqual(prompt.preferredModel, unresolvableCompose)
        XCTAssertEqual(prompt.contextBuilderModelName, unresolvableCompose)
    }
}
