@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

/// What a Context Builder run takes from Settings. Cursor effort and speed pinned through the
/// Settings write path both reach `ContextBuilderResolvedRunAuthority`, the only place a run
/// receives its model parameters, and a run uses the agent chosen there or fails.
@MainActor
final class ContextBuilderACPSettingsPinPropagationTests: XCTestCase {
    private static let modelRaw = "grok-4.6"

    func testSettingsPinnedCursorEffortAndSpeedReachRunAuthority() async throws {
        let store = try makeIsolatedStore()
        let (window, tabID) = await makeWindow()
        addTeardownBlock { @MainActor in
            _ = await window.mcpServer.setWindowToolsEnabled(false)
        }
        window.apiSettingsViewModel.isCursorConnected = true
        window.apiSettingsViewModel.test_completeContextBuilderProviderValidation(verifiedProviders: [.cursor])
        store.setGlobalAgentModelsProfile(
            AgentModelsSettingsProfile(
                contextBuilderAgentRaw: AgentProviderKind.cursor.rawValue,
                contextBuilderModelsByAgent: [AgentProviderKind.cursor.rawValue: Self.modelRaw]
            ),
            contextBuilderWriteIntent: .userInitiated
        )
        let viewModel = ContextBuilderAgentViewModel(
            promptManager: window.promptManager,
            workspaceManager: window.workspaceManager,
            mcpServer: window.mcpServer,
            oracleViewModel: window.oracleViewModel,
            settingsManager: store
        )
        XCTAssertEqual(viewModel.selectedAgent, .cursor)
        XCTAssertEqual(viewModel.selectedModelRaw, Self.modelRaw)
        let effort = pin(kind: .thinking, configID: "effort", valueRaw: "xhigh")
        let speed = pin(kind: .speed, configID: "fast", valueRaw: "false")
        for pin in [effort, speed] {
            viewModel.setContextBuilderModelParameter(
                .set(pin),
                expectedProviderID: .cursor,
                expectedModelRaw: Self.modelRaw,
                expectedScope: viewModel.contextBuilderEditingScope
            )
        }
        XCTAssertEqual(viewModel.contextBuilderModelParameters, [effort, speed])

        let authority = try await resolveAuthority(viewModel, window, tabID)

        XCTAssertEqual(authority.agentKind, .cursor)
        XCTAssertEqual(authority.modelRaw, Self.modelRaw)
        XCTAssertEqual(authority.modelParameterSelections, [effort, speed])
        // The UI-run and MCP-override reads use the same eligibility predicate over the same
        // profile, so they see the same two pins.
        XCTAssertEqual(
            store.effectiveAgentModelsProfile(workspaceID: window.workspaceManager.activeWorkspaceID)
                .contextBuilderModelParameterSelections(for: .cursor, modelRaw: Self.modelRaw),
            authority.modelParameterSelections
        )
    }

    /// Codex is chosen, but its check at launch didn't pass, and Claude Code works. A call checks Codex
    /// again: it fails with the reason while that check fails, and is resolved to Codex once it passes.
    func testCallChecksTheChosenAgentAgainAndTakesNoOther() async throws {
        let codex = CodexCheck()
        let setup = try await makeSetup(codex)
        XCTAssertEqual(setup.viewModel.selectedAgent, .codexExec)
        XCTAssertEqual(setup.viewModel.selectionProblem, ContextBuilderSelectionProblem.checkFailed(.codexExec).message)

        do {
            let authority = try await resolveAuthority(setup.viewModel, setup.window, setup.tabID)
            XCTFail("The call was resolved to \(authority.agentKind)")
        } catch {
            // The client gets this text after "Error: ".
            XCTAssertEqual(
                mcpErrorRenderingText(error),
                "Context Builder didn't start. Codex CLI is chosen for Context Builder, but its connection check failed. Try again in a moment. If that doesn't help, reconnect Codex CLI in Settings > CLI Providers, or choose another agent in Settings > Agent Models. Tell the user."
            )
        }

        codex.passes = true
        let authority = try await resolveAuthority(setup.viewModel, setup.window, setup.tabID)
        XCTAssertEqual(authority.agentKind, .codexExec)
        XCTAssertEqual(authority.modelRaw, "gpt-5.6-sol-low")
        XCTAssertNil(setup.viewModel.selectionProblem)
    }

    /// Codex runs as long as its current token works, also when it can't get a new one. A call is refused
    /// only when that token doesn't work either.
    func testCallRunsOnCodexWhoseSignInCannotBeRefreshed() async throws {
        let signedIn = try await makeSetup(CodexManagedAuthRecoveryService { UnrefreshableCodex(tokenWorks: true) })
        let authority = try await resolveAuthority(signedIn.viewModel, signedIn.window, signedIn.tabID)
        XCTAssertEqual(authority.agentKind, .codexExec)

        let signedOut = try await makeSetup(CodexManagedAuthRecoveryService { UnrefreshableCodex(tokenWorks: false) })
        do {
            let authority = try await resolveAuthority(signedOut.viewModel, signedOut.window, signedOut.tabID)
            XCTFail("The call was resolved to \(authority.agentKind)")
        } catch {
            XCTAssertEqual(error as? ContextBuilderSelectionProblem, .checkFailed(.codexExec))
        }
    }

    /// Codex passed its check, and then its sign-in ended while the app was open. The run fails, so the next
    /// call checks Codex again and says what's wrong. The failed run alone isn't shown as a failed check.
    func testACallAfterAFailedRunChecksCodexAgain() async throws {
        let codex = CodexCheck()
        let setup = try await makeSetup(codex, codexIsReady: true)
        _ = try await failureOfRun(setup)
        XCTAssertEqual(setup.started.agents, [.codexExec])
        XCTAssertEqual(codex.count, 0)
        XCTAssertNil(setup.viewModel.selectionProblem)

        do {
            let authority = try await resolveAuthority(setup.viewModel, setup.window, setup.tabID)
            XCTFail("The call was resolved to \(authority.agentKind)")
        } catch {
            XCTAssertEqual(error as? ContextBuilderSelectionProblem, .checkFailed(.codexExec))
        }

        codex.passes = true
        for _ in 1 ... 2 {
            let authority = try await resolveAuthority(setup.viewModel, setup.window, setup.tabID)
            XCTAssertEqual(authority.agentKind, .codexExec)
        }
        XCTAssertEqual(codex.count, 2, "Codex isn't checked again after it has passed")
    }

    /// A run that Codex refused needs to know whether a refresh works. A check that is still running can't
    /// tell it.
    func testARefreshDoesNotTakeTheResultOfARunningCheck() async {
        let gate = StartupTestHeldGate()
        let service = CodexManagedAuthRecoveryService { UnrefreshableCodex(tokenWorks: true, checkGate: gate) }
        let check = Task { await service.checkManagedAccount() }
        let checkRuns = await startupTestWaitBounded { gate.isWaiting }
        XCTAssertTrue(checkRuns)

        let refresh = Task { await service.refreshManagedAccount() }
        var refreshed: CodexManagedAuthRefreshResult?
        Task { refreshed = await refresh.value }
        let refreshEnded = await startupTestWaitBounded { refreshed != nil }
        XCTAssertTrue(refreshEnded, "The refresh waits for the check")
        gate.release()

        let results = await (check: check.value, refresh: refresh.value)
        XCTAssertEqual(results.check, .recovered(account: CodexManagedAccount(accountType: "chatgpt")))
        XCTAssertEqual(results.refresh, .requiresUserLogin(message: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage))
    }

    /// A login waits for a running check to end. The account that the check finds isn't the new sign-in, so
    /// the login still opens the browser.
    func testALoginOpensTheBrowserAfterARunningCheck() async {
        let gate = StartupTestHeldGate()
        let browser = Browser()
        let service = CodexManagedAuthRecoveryService { UnrefreshableCodex(tokenWorks: true, checkGate: gate) }
        let check = Task { await service.checkManagedAccount() }
        let checkRuns = await startupTestWaitBounded { gate.isWaiting }
        XCTAssertTrue(checkRuns)

        let login = Task { await service.startManagedChatgptLogin { browser.pages.append($0) } }
        let opensDuringTheCheck = await startupTestWaitBounded(seconds: 0.3) { !browser.pages.isEmpty }
        XCTAssertFalse(opensDuringTheCheck)
        gate.release()

        let result = await login.value
        XCTAssertEqual(browser.pages, [UnrefreshableCodex.loginPage])
        guard case .authenticated = result else { return XCTFail("\(result)") }
        _ = await check.value
    }

    /// The Run button follows the same rule: the run fails with the reason and launches no agent, not
    /// even the stand-in that this test has for one.
    func testRunButtonStartsNoOtherAgent() async throws {
        let setup = try await makeSetup(CodexCheck())
        let message = try await failureOfRun(setup)
        XCTAssertEqual(message, ContextBuilderSelectionProblem.checkFailed(.codexExec).message)
        XCTAssertEqual(setup.started.agents, [])
    }

    /// With nothing chosen, a run right after launch waits for the checks and then takes the
    /// recommendation. Until then the view model holds a placeholder, which must not run.
    func testRunBeforeTheLaunchCheckTakesTheRecommendation() async throws {
        let codex = CodexCheck()
        codex.passes = true
        codex.gate = StartupTestHeldGate()
        let setup = try await makeSetup(codex, codexIsChosen: false, claudeWorks: false, launchCheckHasEnded: false)
        XCTAssertEqual(setup.viewModel.selectedAgent, .claudeCode, "Precondition: the placeholder")

        setup.viewModel.runContextBuilderAgent()
        let checkStarted = await startupTestWaitBounded { codex.count > 0 }
        XCTAssertTrue(checkStarted, "\(setup.viewModel.agentRunState)")
        XCTAssertTrue(setup.viewModel.agentRunState.isRunning, "\(setup.viewModel.agentRunState)")
        codex.gate?.release()
        let agentStarted = await startupTestWaitBounded { !setup.started.agents.isEmpty }
        XCTAssertTrue(agentStarted, "\(setup.viewModel.agentRunState)")
        XCTAssertEqual(setup.started.agents, [.codexExec])
        XCTAssertEqual(setup.viewModel.runAgentKind, .codexExec)
    }

    /// With nothing chosen, the only connected agent failed its check at launch, for example because the
    /// Mac was offline. Run checks it again, so it isn't lost until the app restarts. Until an agent is
    /// ready, the header names none, because the run could start another one.
    func testRunWithNothingChosenChecksAFailedAgentAgain() async throws {
        let codex = CodexCheck()
        let setup = try await makeSetup(codex, codexIsChosen: false, claudeWorks: false)
        let message = try await failureOfRun(setup)
        XCTAssertEqual(message, ContextBuilderSelectionProblem.noAgentReady.message)
        XCTAssertEqual(setup.started.agents, [])
        XCTAssertEqual(setup.viewModel.selectionTitle, "Automatic")
        XCTAssertEqual(setup.viewModel.runTitle, "Automatic")

        // The Run button stays disabled until the failed run has released the tab.
        let isFree = await startupTestWaitBounded(seconds: 30) { setup.viewModel.tabsHeldAgainstNewRun.isEmpty }
        XCTAssertTrue(isFree)
        codex.passes = true
        setup.viewModel.runContextBuilderAgent()
        let agentStarted = await startupTestWaitBounded(seconds: 30) { !setup.started.agents.isEmpty }
        XCTAssertTrue(agentStarted, "\(setup.viewModel.agentRunState)")
        XCTAssertEqual(setup.started.agents, [.codexExec])
        XCTAssertTrue(setup.viewModel.runTitle.hasPrefix("Codex CLI · "), setup.viewModel.runTitle)
    }

    /// A chosen agent stays in the header while it's disconnected, but its models are looked up only while
    /// it's connected.
    func testModelsOfADisconnectedAgentAreNotLookedUp() async throws {
        let setup = try await makeSetup(CodexCheck())
        let viewModel = setup.viewModel
        XCTAssertEqual(viewModel.test_agentsWithModelLookup, [.codexExec])
        let title = viewModel.selectionTitle
        XCTAssertTrue(title.hasPrefix("Codex CLI · "), title)

        setup.apiSettings.isCodexConnected = false
        let hasStopped = await startupTestWaitBounded(seconds: 30) { viewModel.test_agentsWithModelLookup.isEmpty }
        XCTAssertTrue(hasStopped)
        XCTAssertEqual(viewModel.selectionTitle, title)
        setup.apiSettings.isCodexConnected = true
        let hasStarted = await startupTestWaitBounded(seconds: 30) { viewModel.test_agentsWithModelLookup == [.codexExec] }
        XCTAssertTrue(hasStarted)

        for agent in [AgentProviderKind.openCode, .cursor, .grokBuild] {
            setup.store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: agent.rawValue,
                    contextBuilderModelsByAgent: [agent.rawValue: "chosen-model"]
                ),
                contextBuilderWriteIntent: .userInitiated
            )
            viewModel.refreshActiveSessionBindings()
            XCTAssertEqual(viewModel.selectedAgent, agent)
            XCTAssertEqual(viewModel.test_agentsWithModelLookup, [], agent.rawValue)
            XCTAssertEqual(viewModel.chooserProbeContext, .unavailable, agent.rawValue)
        }
    }

    /// The app picked Codex by itself, which it may change later. A click on that same row makes it the
    /// user's choice, so it stays when Codex disconnects.
    func testClickOnTheShownRecommendationKeepsIt() async throws {
        let codex = CodexCheck()
        codex.passes = true
        let setup = try await makeSetup(codex, codexIsChosen: false, codexIsReady: true)
        let workspaceID = try XCTUnwrap(setup.window.workspaceManager.activeWorkspaceID)
        let engine = AutoRecommendationEngine(
            settingsStore: setup.store,
            profileSettingsManager: setup.store,
            apiSettingsViewModel: setup.apiSettings
        )
        XCTAssertTrue(engine.autoApplyRecommendationsIfEligible(for: workspaceID))
        setup.viewModel.refreshActiveSessionBindings()
        XCTAssertEqual(setup.viewModel.selectedAgent, .codexExec, "Precondition: the app's own pick is shown")
        XCTAssertFalse(setup.store.hasUserSetGlobalContextBuilderAgentDefaults)
        let picked = setup.viewModel.selectedModelRaw

        setup.viewModel.selectModel(picked, of: .codexExec)
        setup.apiSettings.isCodexConnected = false
        XCTAssertFalse(engine.autoApplyRecommendationsIfEligible(for: workspaceID), "The app changed the choice")

        let profile = setup.store.globalAgentModelsProfile()
        XCTAssertEqual(profile.contextBuilderAgentRaw, AgentProviderKind.codexExec.rawValue)
        XCTAssertEqual(profile.contextBuilderModelsByAgent?[AgentProviderKind.codexExec.rawValue], picked)
    }

    /// A provider's model list can change while a menu is open. A click in that menu still saves the
    /// model that was clicked, and a call is resolved to it.
    func testClickInAnOpenMenuKeepsTheClickedModel() async throws {
        let registry = AgentACPModelRegistry.shared
        registry.test_reset(providerID: .grokBuild)
        defer { registry.test_reset(providerID: .grokBuild) }
        func refreshList(_ models: [String]) {
            let options = models.map {
                AgentModelOption(rawValue: $0, displayName: $0, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
            }
            registry.updateDiscoveredModels(ACPDiscoveredSessionModels(options: options, currentModelRaw: models[0]), for: .grokBuild)
        }

        for menu in ["Context Builder", "Agent Models"] {
            refreshList(["grok-shown", "grok-clicked"])
            let setup = try await makeSetup(CodexCheck(), codexIsChosen: false, claudeWorks: false)
            setup.apiSettings.isGrokBuildConnected = true
            setup.apiSettings.test_completeContextBuilderProviderValidation(verifiedProviders: [.grokBuild])
            setup.store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: AgentProviderKind.grokBuild.rawValue,
                    contextBuilderModelsByAgent: [AgentProviderKind.grokBuild.rawValue: "grok-shown"]
                ),
                contextBuilderWriteIntent: .userInitiated
            )
            setup.viewModel.refreshActiveSessionBindings()
            XCTAssertEqual(setup.viewModel.selectedModelRaw, "grok-shown", "Precondition: \(menu)")
            let openMenu = setup.viewModel.modelOptions(for: .grokBuild)
            let clicked = try XCTUnwrap(openMenu.first { $0.rawValue == "grok-clicked" }, menu)

            refreshList(["grok-shown"])
            if menu == "Context Builder" {
                setup.viewModel.selectModel(clicked.rawValue, of: .grokBuild)
            } else {
                let prompt = PromptViewModel(
                    fileManager: setup.window.workspaceFilesViewModel,
                    apiSettingsViewModel: setup.apiSettings,
                    windowID: -1,
                    settingsManager: WindowSettingsManager(windowID: -1, store: setup.store)
                )
                prompt.selectContextBuilderModel(clicked.rawValue, of: .grokBuild)
            }

            let profile = setup.store.globalAgentModelsProfile()
            XCTAssertEqual(profile.contextBuilderAgentRaw, AgentProviderKind.grokBuild.rawValue, menu)
            XCTAssertEqual(profile.contextBuilderModelsByAgent?[AgentProviderKind.grokBuild.rawValue], "grok-clicked", menu)
            setup.viewModel.refreshActiveSessionBindings()
            XCTAssertEqual(setup.viewModel.selectedModelRaw, "grok-clicked", menu)
            // Not the Run button: with Grok connected, a run in the window starts the real model polling.
            let authority = try await resolveAuthority(setup.viewModel, setup.window, setup.tabID)
            XCTAssertEqual(authority.agentKind, .grokBuild, menu)
            XCTAssertEqual(authority.modelRaw, "grok-clicked", menu)
        }
    }

    /// A check that takes too long ends the wait, and its late result counts for the next run.
    func testSlowCheckFailsTheRunAndCountsForTheNext() async throws {
        let codex = CodexCheck()
        codex.passes = true
        codex.gate = StartupTestHeldGate()
        let apiSettings = try await makeSetup(codex).apiSettings
        let selection = AgentModelCatalog.NormalizedAgentSelection(agent: .codexExec, modelRaw: "gpt-5.6-sol-low")

        let slow = await apiSettings.contextBuilderProblemAfterCheck(with: selection, limit: .milliseconds(20))
        XCTAssertEqual(slow, .checkTimedOut(.codexExec))

        codex.gate?.release()
        let isKept = await startupTestWaitBounded { apiSettings.contextBuilderVerifiedCLIProviders.contains(.codexExec) }
        XCTAssertTrue(isKept)
        let next = await apiSettings.contextBuilderProblemAfterCheck(with: selection)
        XCTAssertNil(next)
        XCTAssertEqual(codex.count, 1)
    }

    // MARK: - Fixtures

    /// The Codex connection check, which passes when the test says so.
    @MainActor
    private final class CodexCheck: CodexManagedAuthRecovering {
        var passes = false
        var gate: StartupTestHeldGate?
        private(set) var count = 0

        func checkManagedAccount() async -> CodexManagedAuthRefreshResult {
            count += 1
            await gate?.wait()
            return passes ? .recovered(account: nil) : .requiresUserLogin(message: "")
        }

        func refreshManagedAccount() async -> CodexManagedAuthRefreshResult {
            .requiresUserLogin(message: "unused")
        }

        func managedAccountSnapshot() async -> CodexManagedAccount? {
            nil
        }

        func startManagedChatgptLogin(
            openURL _: @MainActor @escaping @Sendable (URL) -> Void
        ) async -> CodexManagedChatgptLoginResult {
            .failed(message: "unused")
        }

        func startManagedChatgptDeviceCodeLogin(
            presentDeviceCode _: @MainActor @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) -> Void
        ) async -> CodexManagedChatgptLoginResult {
            .failed(message: "unused")
        }

        func logoutManagedAccount() async -> CodexManagedAuthLogoutResult {
            .signedOut
        }
    }

    @MainActor
    private final class Browser {
        var pages: [URL] = []
    }

    /// Codex with a sign-in that can't be refreshed any more. Asked for a refresh, it answers as if nobody
    /// were signed in, even while its current token still works. A login gives it a new sign-in.
    private actor UnrefreshableCodex: CodexManagedAuthRPCClient {
        static let loginPage = URL(string: "https://login.invalid")!
        private let tokenWorks: Bool
        private let checkGate: StartupTestHeldGate?
        private var hasNewSignIn = false

        init(tokenWorks: Bool, checkGate: StartupTestHeldGate? = nil) {
            self.tokenWorks = tokenWorks
            self.checkGate = checkGate
        }

        func request(method: String, params: [String: Any]?, timeout _: TimeInterval?) async throws -> [String: Any] {
            if method == "account/login/start" {
                hasNewSignIn = true
                return ["type": "chatgpt", "loginId": "login", "authUrl": Self.loginPage.absoluteString]
            }
            let asksForRefresh = params?["refreshToken"] as? Bool == true
            if !asksForRefresh {
                await checkGate?.wait()
            }
            let isSignedIn = hasNewSignIn || (tokenWorks && !asksForRefresh)
            return ["account": isSignedIn ? ["type": "chatgpt"] : NSNull() as Any, "requiresOpenaiAuth": true]
        }

        func updateDefaultRequestTimeout(_: TimeInterval?) async {}
        func startIfNeeded() async throws {}
        func stop() async {}
        func subscribeNotifications() async -> AsyncStream<CodexAppServerClient.Notification> {
            AsyncStream { $0.finish() }
        }
    }

    private struct EmptyProvider: HeadlessAgentProvider {
        func streamAgentMessage(_: AgentMessage, runID _: UUID?) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func dispose() async {}
    }

    /// Keeps the model polling from starting Codex.
    private struct NoModelList: CodexModelListingClient {
        func listModels(limit _: Int) async throws -> [CodexAppServerClient.RemoteModel] {
            throw CancellationError()
        }

        func stop() async {}
    }

    @MainActor
    private final class StartedAgents {
        var agents: [AgentProviderKind] = []
    }

    private struct Setup {
        let viewModel: ContextBuilderAgentViewModel
        let window: WindowState
        let tabID: UUID
        let store: GlobalSettingsStore
        let apiSettings: APISettingsViewModel
        let started: StartedAgents
    }

    /// Codex is connected and, unless `codexIsReady`, hasn't passed its check at launch.
    private func makeSetup(
        _ codex: any CodexManagedAuthRecovering,
        codexIsChosen: Bool = true,
        codexIsReady: Bool = false,
        claudeWorks: Bool = true,
        launchCheckHasEnded: Bool = true
    ) async throws -> Setup {
        let store = try makeIsolatedStore()
        let (window, tabID) = await makeWindow()
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let polling = CodexModelPollingService(client: NoModelList())
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            codexModelPollingService: polling,
            codexManagedAuthRecovery: codex
        )
        addTeardownBlock { @MainActor in
            apiSettings.prepareForWindowClose()
            _ = await window.mcpServer.setWindowToolsEnabled(false)
        }
        apiSettings.isCodexConnected = true
        apiSettings.isClaudeCodeConnected = claudeWorks
        apiSettings.isOpenCodeConnected = false
        apiSettings.isCursorConnected = false
        apiSettings.isGrokBuildConnected = false
        if launchCheckHasEnded {
            apiSettings.test_completeContextBuilderProviderValidation(
                verifiedProviders: Set((claudeWorks ? [.claudeCode] : []) + (codexIsReady ? [.codexExec] : []))
            )
        }
        window.promptManager.setAPISettingsViewModel(apiSettings)
        if codexIsChosen {
            store.setGlobalAgentModelsProfile(
                AgentModelsSettingsProfile(
                    contextBuilderAgentRaw: AgentProviderKind.codexExec.rawValue,
                    contextBuilderModelsByAgent: [AgentProviderKind.codexExec.rawValue: "gpt-5.6-sol-low"]
                ),
                contextBuilderWriteIntent: .userInitiated
            )
        }
        let started = StartedAgents()
        let viewModel = ContextBuilderAgentViewModel(
            promptManager: window.promptManager,
            workspaceManager: window.workspaceManager,
            mcpServer: window.mcpServer,
            oracleViewModel: window.oracleViewModel,
            settingsManager: store,
            providerFactory: { agent, _, _, _ in
                started.agents.append(agent)
                return EmptyProvider()
            },
            codexModelPollingService: polling
        )
        return Setup(
            viewModel: viewModel, window: window, tabID: tabID, store: store, apiSettings: apiSettings, started: started
        )
    }

    /// Presses Run and returns the reason that the run failed with.
    private func failureOfRun(_ setup: Setup) async throws -> String {
        setup.viewModel.runContextBuilderAgent()
        let ended = await startupTestWaitBounded(seconds: 30) { !setup.viewModel.agentRunState.isRunning }
        guard ended, case let .failed(message) = setup.viewModel.agentRunState else {
            XCTFail("\(setup.viewModel.agentRunState)")
            return ""
        }
        return message
    }

    private func resolveAuthority(
        _ viewModel: ContextBuilderAgentViewModel,
        _ window: WindowState,
        _ tabID: UUID
    ) async throws -> ContextBuilderResolvedRunAuthority {
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        var nested = MCPServerViewModel.TabContextSnapshot(
            tabID: tabID,
            windowID: window.mcpServer.windowID,
            workspaceID: workspace.id,
            promptText: "",
            selection: StoredSelection(),
            selectedMetaPromptIDs: [],
            selectedContextBuilderPromptIDs: [],
            tabName: "",
            runID: nil,
            explicitlyBound: true
        )
        nested.frozenLookupContext = .visibleWorkspace
        return try await viewModel.resolveMCPRunAuthority(
            identity: WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID),
            nestedTabContext: nested,
            workspaceContext: nil,
            responseType: nil
        )
    }

    private func pin(kind: ACPModelParameterKind, configID: String, valueRaw: String) -> ACPModelParameterSelection {
        ACPModelParameterSelection(
            providerID: .cursor,
            baseModelRaw: Self.modelRaw,
            kind: kind,
            configID: configID,
            valueRaw: valueRaw
        )
    }

    private func makeIsolatedStore() throws -> GlobalSettingsStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderACPSettingsPinPropagationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ContextBuilderACPSettingsPinPropagationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("Settings/globalSettings.json"))
        )
    }

    private func makeWindow() async -> (WindowState, UUID) {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let window = ACPModelParameterTestSupport.makeWindowWithoutLiveProviderCatalogs()
        await window.workspaceManager.awaitInitialized()
        _ = await window.mcpServer.setWindowToolsEnabled(true)
        let tab = ComposeTabState(name: "Pins")
        let workspace = WorkspaceModel(
            name: "Context Builder pins",
            repoPaths: [FileManager.default.temporaryDirectory.path],
            composeTabs: [tab],
            activeComposeTabID: tab.id
        )
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.promptManager.loadComposeTabsFromWorkspace(workspace)
        return (window, tab.id)
    }
}
