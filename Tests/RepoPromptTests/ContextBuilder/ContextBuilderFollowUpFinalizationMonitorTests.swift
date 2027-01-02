import Combine
import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class ContextBuilderFollowUpFinalizationMonitorTests: XCTestCase {
    private var originalMCPAutoStart = false
    private var chatWorkspaceRoot: URL!

    override func setUp() async throws {
        try await super.setUp()
        originalMCPAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        chatWorkspaceRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextBuilderFollowUpFinalizationMonitorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: chatWorkspaceRoot, withIntermediateDirectories: true)
        await ChatDataService.test_setWorkspaceRootOverride(chatWorkspaceRoot)
    }

    override func tearDown() async throws {
        await ChatDataService.test_setWorkspaceRootOverride(nil)
        try? FileManager.default.removeItem(at: chatWorkspaceRoot)
        GlobalSettingsStore.shared.setMCPAutoStart(originalMCPAutoStart, commit: false)
        try await super.tearDown()
    }

    func testSingleOraclePreservesPreparedUserEntryBytes() async throws {
        let (window, _, tabID) = try await makeCompositionWithComposeTab(workspaceName: "Single Oracle")
        let prompt = "  Check cafe\u{301}.\r\n\tKeep this line.  \n"
        let wrapped = "<user_instructions>\n\(prompt)\n</user_instructions>"

        for mode in [HeadlessMode.plan, .review, .chat] {
            for input in [prompt, wrapped] {
                let prepared = ContextBuilderGroupedPrompt.prepare(mode: mode, prompt: input, oracleCount: 1)
                XCTAssertEqual(Data(prepared.utf8), Data(input.utf8), "\(mode)")

                let message = try await window.promptManager.buildHeadlessAIMessage(
                    from: HeadlessContextSnapshot(
                        tabID: tabID,
                        promptText: prepared,
                        selection: StoredSelection(),
                        reviewGitContext: .automaticOnly(base: "HEAD")
                    ),
                    mode: mode
                )
                let entry = try XCTUnwrap(message.conversationMessages.last(where: { $0.role == .user }))
                XCTAssertEqual(Data(entry.content.utf8), Data(wrapped.utf8), "\(mode)")
            }
        }
    }

    func testGroupedPromptAppendsOnlyTheInstructionsForItsMode() {
        let prompt = "  Check cafe\u{301}.\r\n\tKeep this line.  \n"
        let citations = """
        Cite each important factual claim with one or more tool-ready `path:start-end` references drawn from the frozen Context Builder evidence. Label each cited claim as a direct observation or an inference. For an inference, identify and cite the supporting observations. Ground important recommendations in those cited claims.
        """
        let review = """
        Review the frozen package independently. Check the task's exact requirements against observed evidence.
        Treat command and test output as stronger evidence than claims of success, and flag unresolved errors or failed verification.
        Report concrete correctness, regression, state-safety, and test gaps with file references. Do not synthesize other Oracle answers.

        \(citations)
        """

        for (mode, expected) in [
            (HeadlessMode.plan, prompt + "\n\n" + citations),
            (.review, prompt + "\n\n" + review),
            (.chat, prompt)
        ] {
            let prepared = ContextBuilderGroupedPrompt.prepare(mode: mode, prompt: prompt, oracleCount: 3)
            XCTAssertEqual(Data(prepared.utf8), Data(expected.utf8), "\(mode)")
        }
    }

    func testInactivityTimeoutPreservesPartialResponseAndAddsMarker() async throws {
        let clock = ContextBuilderFollowUpFinalizationTestClock()
        let cancellationRecorder = ContextBuilderFollowUpCancellationRecorder()
        let finalizationGate = ContextBuilderFollowUpCancellationGate()
        let (events, continuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream()
        defer { continuation.finish() }

        let result = try await ContextBuilderFollowUpFinalizationMonitor.wait(
            activityEvents: events,
            configuration: ContextBuilderFollowUpFinalizationConfiguration(
                overallTimeout: 100,
                inactivityTimeout: 10,
                checkInterval: 10
            ),
            clock: { clock.now() },
            sleep: { seconds in
                clock.advance(by: seconds)
                await Task.yield()
            },
            waitForFinalization: {
                try await finalizationGate.wait()
            },
            partialResponse: {
                "Partial answer"
            },
            cancelStreaming: {
                await cancellationRecorder.record()
            }
        )

        guard case let .timedOut(timeout) = result else {
            return XCTFail("Expected a typed timeout result")
        }
        XCTAssertEqual(timeout.partialText, "Partial answer")
        XCTAssertEqual(
            timeout.marker,
            "[RepoPrompt: response ended after 10 s without stream activity; content above is partial]"
        )
        XCTAssertEqual(timeout.responseText, "Partial answer\n\n\(timeout.marker)")
        XCTAssertTrue(timeout.errorMessage.contains("no streaming/finalization activity"))
        let cancellationCount = await cancellationRecorder.count()
        XCTAssertEqual(cancellationCount, 1)
    }

    func testTimeoutWithOnlyControlMarkupLeftIsAnEmptyResponse() async throws {
        let clock = ContextBuilderFollowUpFinalizationTestClock()
        let cancellationRecorder = ContextBuilderFollowUpCancellationRecorder()
        let finalizationGate = ContextBuilderFollowUpCancellationGate()
        let (events, continuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream()
        defer { continuation.finish() }

        do {
            _ = try await ContextBuilderFollowUpFinalizationMonitor.wait(
                activityEvents: events,
                configuration: ContextBuilderFollowUpFinalizationConfiguration(
                    overallTimeout: 100,
                    inactivityTimeout: 10,
                    checkInterval: 10
                ),
                clock: { clock.now() },
                sleep: { seconds in
                    clock.advance(by: seconds)
                    await Task.yield()
                },
                waitForFinalization: {
                    try await finalizationGate.wait()
                },
                partialResponse: {
                    "  \n"
                },
                cancelStreaming: {
                    await cancellationRecorder.record()
                }
            )
            XCTFail("Expected the marker-only timeout to fail as an empty response")
        } catch let error as OracleContextBuilderCompletionError {
            XCTAssertEqual(error, .emptyProcessedContent)
        }
        let cancellationCount = await cancellationRecorder.count()
        XCTAssertEqual(cancellationCount, 1)
    }

    func testInactivityTimeoutSettlementPersistsMarkedResponseAcrossReplyPreviewAndReload() async throws {
        let partialText = "Partial answer"
        let fixture = try await makeSettlementFixture(partialText: partialText, claimsTab: true)
        let composition = fixture.composition
        let workspace = fixture.workspace
        let createdSession = fixture.oracleSession
        let fileURL = fixture.fileURL
        let queryID = fixture.queryID

        let clock = ContextBuilderFollowUpFinalizationTestClock()
        let cancellationRecorder = ContextBuilderFollowUpCancellationRecorder()
        let finalizationGate = ContextBuilderFollowUpCancellationGate()
        let (events, continuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream()
        defer { continuation.finish() }
        let finalizationResult = try await ContextBuilderFollowUpFinalizationMonitor.wait(
            activityEvents: events,
            configuration: ContextBuilderFollowUpFinalizationConfiguration(
                overallTimeout: 100,
                inactivityTimeout: 10,
                checkInterval: 10
            ),
            clock: { clock.now() },
            sleep: { seconds in
                clock.advance(by: seconds)
                await Task.yield()
            },
            waitForFinalization: {
                try await finalizationGate.wait()
            },
            partialResponse: {
                partialText
            },
            cancelStreaming: {
                await cancellationRecorder.record()
            }
        )

        // The settlement runs inside the MCP call that holds the tab, as it does for a real answer.
        let viewModel = composition.contextBuilderAgentViewModel
        let reply = try await viewModel.performAdmittedMCPCall(
            forTabID: fixture.tabSession.tabID,
            controlToken: XCTUnwrap(fixture.controlToken)
        ) {
            try await viewModel.settleFollowUpFinalization(
                finalizationResult,
                oracleViewModel: composition.oracleViewModel,
                queryID: queryID,
                oracleSession: createdSession,
                originWorkspaceID: workspace.id,
                modeName: "plan",
                session: fixture.tabSession
            )
        }

        let response = try XCTUnwrap(reply.response)
        let preview = try XCTUnwrap(fixture.tabSession.backgroundPlanResponsePreviewText)
        let persistedMessage = try XCTUnwrap(composition.oracleViewModel.getChatMessage(withId: queryID))
        let reloadedSession = try await ChatDataService().loadChatSession(from: fileURL)
        let reloadedMessage = try XCTUnwrap(reloadedSession.messages.first(where: { $0.id == queryID }))
        let marker = "[RepoPrompt: response ended after 10 s without stream activity; content above is partial]"

        XCTAssertEqual(response, partialText + "\n\n" + marker)
        XCTAssertEqual(preview, response)
        XCTAssertEqual(persistedMessage.content, response)
        XCTAssertEqual(reloadedMessage.rawText, response)
        XCTAssertTrue(response.hasSuffix(marker))
        let cancellationCount = await cancellationRecorder.count()
        XCTAssertEqual(cancellationCount, 1)

        // The timeout is the Oracle's failure, and what did arrive can still be opened.
        guard case let .timedOut(timeout) = finalizationResult else { return XCTFail("Expected a timeout") }
        let activity = composition.workspaceManager.tabActivity.activity(
            for: WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: fixture.tabSession.tabID)
        )
        XCTAssertNil(activity?.builderFailure)
        XCTAssertEqual(activity?.oracleFailure?.message, timeout.errorMessage)
        XCTAssertEqual(activity?.oracleFailure?.chatID, createdSession.shortID)
        XCTAssertEqual(activity?.builderAnswer?.chatID, createdSession.shortID)
    }

    func testReloadKeepsAnAnswerChangedWhileReadingTheChat() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Starting the read synchronously requires Task.immediate") }
        let timeout = OraclePartialResponseTimeout(partialText: "Partial answer", reason: .inactivity(seconds: 10), errorMessage: "Timed out")

        for fromStub in [true, false] {
            let fixture = try await makeSettlementFixture(partialText: timeout.partialText)
            let oracle = fixture.composition.oracleViewModel
            await oracle.loadSessionsFromWorkspace()

            // Save the restored settings so only the answer can trigger the next autosave.
            oracle.autosaveChatHistory()
            await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
            let stub = try XCTUnwrap(oracle.currentSession).listStub()
            if fromStub {
                let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == stub.id })
                oracle.sessions[index] = stub
            }

            // Start the read now and keep the main actor until the edit is in place.
            let load = Task.immediate { @MainActor in
                if fromStub {
                    return await oracle.ensureSessionLoadedForBackground(stub)
                }
                await oracle.loadChatSession(from: fixture.fileURL)
                return oracle.currentSession
            }
            oracle.updateMessage(withId: fixture.queryID) { $0.updateContent(timeout.responseText) }

            let loaded = await load.value
            let row = oracle.sessions.first { $0.id == stub.id }
            XCTAssertEqual(loaded?.id, stub.id)
            XCTAssertEqual(oracle.getChatMessage(withId: fixture.queryID)?.content, timeout.responseText, "fromStub: \(fromStub)")
            XCTAssertEqual(loaded?.messages.last?.rawText, timeout.responseText, "fromStub: \(fromStub)")
            XCTAssertEqual(row?.messages.last?.rawText, timeout.responseText, "fromStub: \(fromStub)")

            oracle.autosaveChatHistory()
            await oracle.drainTrackedAutosaves(for: fixture.workspace.id)
            let saved = try await ChatDataService().loadChatSession(from: fixture.fileURL)
            XCTAssertEqual(saved.messages.last?.rawText, timeout.responseText, "fromStub: \(fromStub)")
        }
    }

    func testTimeoutSettlementThrowsWhenMarkedSnapshotSaveFails() async throws {
        let partialText = "Partial answer"
        let fixture = try await makeSettlementFixture(partialText: partialText)
        let timeout = OraclePartialResponseTimeout(
            partialText: partialText,
            reason: .inactivity(seconds: 10),
            errorMessage: "Timed out"
        )

        do {
            _ = try await fixture.composition.contextBuilderAgentViewModel.settleFollowUpFinalization(
                .timedOut(timeout),
                oracleViewModel: fixture.composition.oracleViewModel,
                queryID: fixture.queryID,
                oracleSession: fixture.oracleSession,
                originWorkspaceID: fixture.workspace.id,
                modeName: "plan",
                session: fixture.tabSession,
                timeoutSessionSaver: { _ in
                    throw ContextBuilderTimeoutSaveTestError.failed
                }
            )
            XCTFail("Expected timeout settlement to propagate the save failure")
        } catch ContextBuilderTimeoutSaveTestError.failed {}

        let reloadedSession = try await ChatDataService().loadChatSession(from: fixture.fileURL)
        let reloadedMessage = try XCTUnwrap(reloadedSession.messages.first(where: { $0.id == fixture.queryID }))
        XCTAssertEqual(reloadedMessage.rawText, partialText)
    }

    func testCancellationDuringTimeoutPersistenceDoesNotRepublishPreviewOrRoute() async throws {
        let partialText = "Partial answer"
        let fixture = try await makeSettlementFixture(partialText: partialText)
        let timeout = OraclePartialResponseTimeout(
            partialText: partialText,
            reason: .inactivity(seconds: 10),
            errorMessage: "Timed out"
        )
        let saveGate = ContextBuilderTimeoutSaveGate()

        let settlementTask = Task { @MainActor in
            try await fixture.composition.contextBuilderAgentViewModel.settleFollowUpFinalization(
                .timedOut(timeout),
                oracleViewModel: fixture.composition.oracleViewModel,
                queryID: fixture.queryID,
                oracleSession: fixture.oracleSession,
                originWorkspaceID: fixture.workspace.id,
                modeName: "plan",
                session: fixture.tabSession,
                timeoutSessionSaver: { session in
                    await saveGate.suspend()
                    return try await fixture.composition.oracleViewModel.autosaveSession(session)
                }
            )
        }

        await saveGate.waitUntilSuspended()
        settlementTask.cancel()
        fixture.tabSession.isBackgroundPlanGenerating = false
        fixture.tabSession.followUpQueries.removeAll()
        fixture.tabSession.backgroundPlanResponseText = nil
        fixture.tabSession.backgroundPlanResponsePreviewText = nil
        fixture.tabSession.generatedAnswerRoute = nil
        await saveGate.resume()

        do {
            _ = try await settlementTask.value
            XCTFail("Expected cancellation after the suspended save")
        } catch is CancellationError {}

        XCTAssertNil(fixture.tabSession.backgroundPlanResponseText)
        XCTAssertNil(fixture.tabSession.backgroundPlanResponsePreviewText)
        XCTAssertNil(fixture.tabSession.generatedAnswerRoute)
    }

    func testNormalCompletionReturnsResponseUnchanged() async throws {
        let cancellationRecorder = ContextBuilderFollowUpCancellationRecorder()
        let (events, continuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream()
        defer { continuation.finish() }
        let expected = "  Complete answer with original whitespace.  \n"

        let result = try await ContextBuilderFollowUpFinalizationMonitor.wait(
            activityEvents: events,
            configuration: ContextBuilderFollowUpFinalizationConfiguration(
                overallTimeout: 100,
                inactivityTimeout: 10,
                checkInterval: 60
            ),
            waitForFinalization: {
                expected
            },
            partialResponse: {
                "unused partial"
            },
            cancelStreaming: {
                await cancellationRecorder.record()
            }
        )

        XCTAssertEqual(result, .completed(expected))
        let cancellationCount = await cancellationRecorder.count()
        XCTAssertEqual(cancellationCount, 0)
    }

    func testLivenessRenewedLaneCompletesAcrossInactivityBudgets() async throws {
        let lane = ContextBuilderFollowUpLivenessLane()
        let monitor = await lane.start(partialText: "unused partial")

        // Activity every 8 s against a 10 s budget, each check 7 s after the latest renewal.
        for renewal in stride(from: 8.0, through: 40.0, by: 8.0) {
            let recorded = await lane.deliverActivity(at: renewal)
            XCTAssertTrue(recorded, "the monitor didn't record activity at \(renewal) s")
            let survived = await lane.check(at: renewal + 7)
            XCTAssertTrue(survived, "the lane timed out 7 s after activity at \(renewal) s")
        }
        let survivedBeforeBudget = await lane.check(at: 49.9)
        XCTAssertTrue(survivedBeforeBudget, "the lane timed out 9.9 s after its last activity")
        lane.finalization.resolve("final answer")

        let result = try await monitor.value
        XCTAssertFalse(lane.deadlineExpired, "the monitor ended only when the lane's deadline cancelled it")
        XCTAssertEqual(result, .completed("final answer"))
        let cancellationCount = await lane.cancellations.count()
        XCTAssertEqual(cancellationCount, 0)
    }

    func testLaneWithoutFurtherLivenessTimesOut() async throws {
        let lane = ContextBuilderFollowUpLivenessLane()
        let monitor = await lane.start(partialText: "Partial answer")

        for renewal in [8.0, 16.0] {
            let recorded = await lane.deliverActivity(at: renewal)
            XCTAssertTrue(recorded, "the monitor didn't record activity at \(renewal) s")
        }
        let survivedBeforeBudget = await lane.check(at: 25.9)
        XCTAssertTrue(survivedBeforeBudget, "the lane timed out 9.9 s after its last activity")
        let survivedAtBudget = await lane.check(at: 26)
        guard !survivedAtBudget else {
            monitor.cancel()
            return XCTFail("the lane survived 10 s without activity")
        }

        let result = try await monitor.value
        XCTAssertFalse(lane.deadlineExpired, "the monitor ended only when the lane's deadline cancelled it")
        guard case let .timedOut(timeout) = result else {
            return XCTFail("Expected a typed timeout result, got \(result)")
        }
        XCTAssertEqual(timeout.reason, .inactivity(seconds: 10))
        XCTAssertEqual(timeout.partialText, "Partial answer")
        let cancellationCount = await lane.cancellations.count()
        XCTAssertEqual(cancellationCount, 1)
    }

    func testUIFollowUpShowsTypedCompletionErrorDescription() async throws {
        let (composition, _, tabID) = try await makeCompositionWithComposeTab(
            workspaceName: "Context Builder UI follow-up failure"
        )
        let viewModel = composition.contextBuilderAgentViewModel
        let message = "Context Builder prepared message was rejected."
        viewModel.installRunTestHooks(.init(
            beforeProcessingProviderEvent: nil,
            providerEventDisposition: nil,
            teardownCompleted: nil,
            runUIFollowUp: { _, _ in
                throw OracleContextBuilderCompletionError.providerStreamFailed(message: message)
            }
        ))

        viewModel.startBackgroundPlanGeneration(tabID: tabID, oracleViewModel: composition.oracleViewModel)
        let session = try XCTUnwrap(viewModel.sessions[tabID])
        let followUp = try XCTUnwrap(session.backgroundPlanTask)
        await followUp.value

        XCTAssertEqual(session.backgroundPlanError, message)
    }

    #if DEBUG
        private func makeGroup(
            primary: String? = AIModel.gpt61SolHigh.rawValue,
            additional: [AIModel] = [.gpt5, .gpt54],
            claimMCP: Bool = false,
            inactive: Bool = false,
            sendPrompt: AIQueriesService.SendPromptOverride? = nil
        ) async throws -> (WindowStateComposition, ContextBuilderAgentViewModel.TabSession, GlobalSettingsStore) {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let store = GlobalSettingsStore(
                defaults: defaults,
                fileStore: GlobalSettingsFileStore(fileURL: chatWorkspaceRoot.appendingPathComponent("\(suite).json"))
            )
            let (window, workspace, tab) = try await makeCompositionWithComposeTab(
                workspaceName: suite, settingsStore: store, prompt: "Check this.", sendPrompt: sendPrompt
            )
            if inactive {
                let manager = window.workspaceManager
                let other = manager.createWorkspace(name: UUID().uuidString, repoPaths: workspace.repoPaths, ephemeral: true)
                let result = await manager.switchWorkspace(to: other, saveState: false)
                XCTAssertTrue(result.didSwitch)
                XCTAssertNotEqual(manager.activeWorkspaceID, workspace.id)
            }
            await window.oracleViewModel.loadSessionsFromWorkspace()
            let presets = GlobalSettingsStore.shared.mcpShowModelPresets()
            GlobalSettingsStore.shared.setMCPShowModelPresets(false, commit: false)
            addTeardownBlock { @MainActor in
                defaults.removePersistentDomain(forName: suite)
                GlobalSettingsStore.shared.setMCPShowModelPresets(presets, commit: false)
            }
            window.apiSettingsViewModel.isOpenAIKeyValid = true
            window.apiSettingsViewModel.isCursorConnected = true
            window.apiSettingsViewModel.test_completeContextBuilderProviderValidation(verifiedProviders: [.cursor])
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: .init(
                planningModelRaw: primary, additionalOracleModelRaws: additional.map(\.rawValue),
                contextBuilderAgentRaw: AgentProviderKind.cursor.rawValue,
                contextBuilderModelsByAgent: [AgentProviderKind.cursor.rawValue: "grok-4.6"]
            ))
            let builder = window.contextBuilderAgentViewModel
            builder.refreshActiveSessionBindings()
            var nested = MCPServerViewModel.TabContextSnapshot(
                tabID: tab, windowID: window.mcpServer.windowID, workspaceID: workspace.id, promptText: "",
                selection: StoredSelection(), selectedMetaPromptIDs: [], selectedContextBuilderPromptIDs: [],
                tabName: "", runID: nil, explicitlyBound: true
            )
            nested.frozenLookupContext = .visibleWorkspace
            let authority = try await builder.resolveMCPRunAuthority(
                identity: .init(workspaceID: workspace.id, tabID: tab), nestedTabContext: nested,
                workspaceContext: nil, responseType: "plan"
            )
            if claimMCP {
                let token = try builder.beginMCPControlledRun(
                    forTabID: tab, workspaceID: workspace.id, responseType: "plan", planModelName: nil
                )
                addTeardownBlock { @MainActor in
                    await builder.clearMCPControlledRun(forTabID: tab, controlToken: token)
                }
            }
            let session = try XCTUnwrap(builder.sessions[tab])
            session.captureMCPFollowUp(authority.configuration, planModelName: nil)
            return (window, session, store)
        }

        private func runMCP(
            _ window: WindowStateComposition, _ tab: UUID, workspaceID: UUID? = nil, mode: HeadlessMode = .plan,
            owner: UUID? = nil, progress: ContextBuilderMCPProgressReporter? = nil
        ) async throws -> ChatSendReply {
            let origin = try XCTUnwrap(workspaceID ?? window.workspaceManager.activeWorkspaceID)
            return try await window.contextBuilderAgentViewModel.runMCPPlanOrQuestion(
                for: WorkspaceSelectionIdentity(workspaceID: origin, tabID: tab),
                oracleViewModel: window.oracleViewModel, agentModeSessionID: owner, agentModeRunID: owner,
                mode: mode, prompt: "  Check cafe\u{301}.\r\n", selection: StoredSelection(),
                reviewGitContext: .automaticOnly(base: "HEAD"), progressReporter: progress
            )
        }

        private func output(_ text: String, completed: Bool = true) -> AsyncThrowingStream<ChatStreamOutput, Error> {
            AsyncThrowingStream { stream in
                stream.yield(ChatStreamOutput(text: text, reasoning: nil, tokens: ChatTokenInfo()))
                if completed {
                    stream.yield(ChatStreamOutput(text: "", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                }
                stream.finish()
            }
        }

        func testMCPDoesNotReplaceAMissingDiscoveryPrimaryWithTheCurrentModel() async throws {
            let (window, session, store) = try await makeGroup(primary: nil)
            let id = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
            store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: .init(planningModelRaw: AIModel.gpt5.rawValue))
            let oracle = window.oracleViewModel
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in throw CancellationError() }
            do {
                _ = try await runMCP(window, session.tabID)
                XCTFail("The follow-up used the current workspace choice")
            } catch let error as ChatToolError {
                XCTAssertEqual(error.code, .invalidParams)
            }
            XCTAssertFalse(oracle.sessions.contains { $0.oracleGroup != nil })
        }

        func testInactiveWorkspaceReducesOnlyAGroupToItsPrimary() async throws {
            let cases: [(name: String, additional: [AIModel], preset: AIModel?, reduced: Bool)] = [
                ("group", [.gpt5], nil, true),
                ("single", [], nil, false),
                ("preset", [.gpt5], .gpt54, false)
            ]
            for row in cases {
                var sends: [AIModel] = []
                let (window, session, _) = try await makeGroup(
                    additional: row.additional, claimMCP: true, inactive: true
                ) { @MainActor [self] _, model in
                    sends.append(model)
                    return (UUID(), output("Answer from \(model.rawValue)"))
                }
                let origin = try XCTUnwrap(session.operationToken?.workspaceID)
                if let model = row.preset {
                    let manager = ModelPresetsManager.shared
                    let previous = manager.presets
                    let settings = GlobalSettingsStore.shared
                    let disabled = settings.mcpTemporarilyDisablePresets()
                    addTeardownBlock { @MainActor in
                        manager.presets = previous
                        settings.setMCPTemporarilyDisablePresets(disabled, commit: false)
                    }
                    manager.presets = [ModelPreset(name: "Plan", model: model)]
                    settings.setMCPTemporarilyDisablePresets(false, commit: false)
                    settings.setMCPShowModelPresets(true, commit: false)
                }

                let reply = try await runMCP(window, session.tabID, workspaceID: origin)
                let expected = row.preset ?? .gpt61SolHigh
                XCTAssertEqual(sends, [expected], row.name)
                XCTAssertEqual(reply.response, "Answer from \(expected.rawValue)", row.name)
                XCTAssertNil(reply.oracleGroup, row.name)
                XCTAssertEqual(reply.reducedToPrimaryForInactiveWorkspace, row.reduced, row.name)
                let note = "Only the primary Oracle answered, because the target workspace isn't the one open in this window. "
                let hint = "Continue this plan conversation with oracle_send: {\"chat_id\":\"\(reply.shortId)\",\"message\":\"<message>\"}"
                XCTAssertEqual(
                    ContextBuilderToolResult.continuationHint(for: reply, mode: "plan", managed: false),
                    (row.reduced ? note : "") + hint, row.name
                )
            }
        }

        /// From the moment the answer's chat exists until the claim ends, the tab shows the Oracle, counted from that
        /// moment, and the finished answer stays in the tab's activity: for one Oracle, for several, and for a
        /// workspace that isn't on screen.
        func testAClaimedAnswerShowsTheOracleFromItsHandoverAndKeepsTheAnswer() async throws {
            let cases: [(label: String, additional: [AIModel], inactive: Bool)] = [
                ("one Oracle", [], false),
                ("several Oracles", [.gpt5, .gpt54], false),
                ("workspace off screen", [], true)
            ]
            for row in cases {
                var key: WorkspaceSelectionIdentity?
                var store: TabActivityStore?
                var signalsAtSend: [TabActivity.Signal?] = []
                @MainActor func answer(_ model: AIModel) -> AsyncThrowingStream<ChatStreamOutput, Error> {
                    signalsAtSend.append(key.flatMap { store?.activity(for: $0)?.signal })
                    return output("Answer from \(model.rawValue)")
                }
                let (window, session, _) = try await makeGroup(
                    additional: row.additional, claimMCP: true, inactive: row.inactive
                ) { @MainActor _, model in
                    (UUID(), answer(model))
                }
                let oracle = window.oracleViewModel
                oracle.setOraclePostPackagingTransportOverrideForTesting { @MainActor _, model in
                    (UUID(), answer(model))
                }
                defer { oracle.setOraclePostPackagingTransportOverrideForTesting(nil) }
                let origin = try XCTUnwrap(session.operationToken?.workspaceID)
                let tabKey = WorkspaceSelectionIdentity(workspaceID: origin, tabID: session.tabID)
                key = tabKey
                store = window.workspaceManager.tabActivity

                let reply = try await runMCP(window, session.tabID, workspaceID: origin)
                let activity = try XCTUnwrap(window.workspaceManager.tabActivity.activity(for: tabKey), row.label)
                let handover = try XCTUnwrap(activity.builder?.answerStartedAt, "No handover: \(row.label)")
                XCTAssertEqual(
                    signalsAtSend, Array(repeating: .oracle(since: handover), count: 1 + row.additional.count),
                    "The tab didn't show the Oracle while it answered: \(row.label)"
                )
                XCTAssertEqual(activity.builderAnswer?.chatID, reply.shortId, row.label)
            }
        }

        func testEveryOracleReceivesTheSamePreparedFollowUpAndSavesTheUnwrappedQuestion() async throws {
            let (window, session, store) = try await makeGroup()
            let id = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
            store.setWorkspaceAgentModelsProfile(workspaceID: id, profile: .init(planningModelRaw: AIModel.gpt5.rawValue))
            let oracle = window.oracleViewModel
            let owner = UUID()
            var messages: [AIMessage] = []
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] message, model in
                messages.append(message)
                return (UUID(), output(model.rawValue))
            }
            for mode in [HeadlessMode.plan, .review, .chat] {
                messages.removeAll()
                let reply = try await runMCP(window, session.tabID, mode: mode, owner: owner)
                let group = try XCTUnwrap(reply.oracleGroup)
                XCTAssertEqual(group.status, .completed)
                XCTAssertEqual(group.oracleResults.compactMap(\.response), [AIModel.gpt61SolHigh, .gpt5, .gpt54].map(\.rawValue))
                XCTAssertEqual(reply.response, AIModel.gpt61SolHigh.rawValue)
                XCTAssertFalse(reply.reducedToPrimaryForInactiveWorkspace)
                let prompt = ContextBuilderGroupedPrompt.prepare(mode: mode, prompt: "  Check cafe\u{301}.\r\n", oracleCount: 3)
                let wrapped = Data("<user_instructions>\n\(prompt)\n</user_instructions>".utf8)
                XCTAssertEqual(messages.count, 3)
                let first = try XCTUnwrap(messages.first)
                let evidence = Data(first.buildTail(embedSystemPrompt: true).utf8)
                for message in messages {
                    XCTAssertEqual(Data(message.buildTail(embedSystemPrompt: true).utf8), evidence)
                    XCTAssertEqual(message.conversationMessages.map { Data($0.content.utf8) }, [wrapped])
                    XCTAssertEqual(message.promptSectionsOrder, first.promptSectionsOrder)
                    XCTAssertEqual(message.disabledPromptSections, first.disabledPromptSections)
                    XCTAssertEqual(message.temperature, first.temperature)
                }
                let chats = oracle.sessions.filter { $0.oracleGroup?.groupID == group.groupID }
                XCTAssertEqual(chats.count, 3)
                for chat in chats {
                    XCTAssertEqual(chat.agentModeSessionID, owner)
                    XCTAssertEqual(chat.agentModeRunID, owner)
                    XCTAssertEqual(chat.composeTabID, session.tabID)
                    XCTAssertEqual(chat.workspaceID, window.workspaceManager.activeWorkspaceID)
                    let saved = try await oracle.chatData.loadChatSession(from: XCTUnwrap(chat.fileURL))
                    let question = try XCTUnwrap(saved.messages.first?.rawText)
                    XCTAssertEqual(Data(question.utf8), Data(prompt.utf8))
                }
            }
        }

        func testPrimaryFailureKeepsTheContinuationAndShowsTheFirstCompletedLane() async throws {
            let (window, session, _) = try await makeGroup()
            let oracle = window.oracleViewModel
            let failures: [(primary: String, reply: String, code: OracleLaneErrorCode, partial: String?)] = [
                (AIModel.gpt61SolHigh.rawValue, "Primary draft", .providerFailed, "Primary draft"),
                (AIModel.gpt61SolHigh.rawValue, oracleToolRequestReply, .providerFailed, nil),
                ("missing-model", "", .modelUnavailable, nil)
            ]
            for mode in [HeadlessMode.plan, .review] {
                for failure in failures {
                    session.mcpRoster?.primary = failure.primary
                    oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, model in
                        guard model == .gpt61SolHigh else { return (UUID(), output(model.displayName)) }
                        return (UUID(), output(failure.reply, completed: failure.partial == nil))
                    }
                    let reply = try await runMCP(window, session.tabID, mode: mode)
                    let group = try XCTUnwrap(reply.oracleGroup)
                    XCTAssertEqual(group.status, .failed)
                    XCTAssertNil(reply.response)
                    XCTAssertEqual(group.primary.error?.code, failure.code)
                    XCTAssertEqual(group.primary.error?.partialResponse, failure.partial)
                    XCTAssertEqual(reply.shortId, group.primary.chatID)
                    XCTAssertEqual(oracle.sessions.first { $0.id == reply.chatId }?.shortID, reply.shortId)
                    XCTAssertEqual(group.oracleResults.compactMap(\.response), [AIModel.gpt5.displayName, AIModel.gpt54.displayName])
                    XCTAssertEqual(session.generatedAnswerRoute?.chatID, group.oracleResults[1].chatID)
                    XCTAssertEqual(session.backgroundPlanResponseText, AIModel.gpt5.displayName)
                    XCTAssertTrue(try XCTUnwrap(session.backgroundPlanResponsePreviewText).contains("Oracle 2"))
                }
            }
        }

        func testSilentAndPartialTimeoutsKeepOnlyTheirOwnTextUntilGroupFinalization() async throws {
            let (window, session, _) = try await makeGroup()
            let builder = window.contextBuilderAgentViewModel
            let oracle = window.oracleViewModel
            var streams: [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = []
            defer { streams.forEach { $0.finish() } }
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, model in
                if model == .gpt61SolHigh {
                    return (UUID(), output("Primary answer"))
                }
                let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                streams.append(continuation)
                if model == .gpt5 {
                    continuation.yield(ChatStreamOutput(text: "Second draft", reasoning: nil, tokens: ChatTokenInfo()))
                }
                return (UUID(), stream)
            }
            var release = false
            builder.followUpTimingForTesting = { query in
                guard let chat = session.followUpQueries.first(where: { $0.value == query })?.key,
                      let group = oracle.sessions.first(where: { $0.id == chat })?.oracleGroup,
                      chat != group.members[0].chatID else { return .production }
                while !release, !Task.isCancelled {
                    await Task.yield()
                }
                return .init(overallTimeout: 0, inactivityTimeout: 0, checkInterval: 0)
            }
            defer { builder.followUpTimingForTesting = nil }
            var phases: [ContextBuilderMCPProgressPhase] = []
            let task = Task { try await runMCP(window, session.tabID, progress: { phases.append($0) }) }
            defer { task.cancel() }
            guard await MCPWindowTestSupport.waitUntil({
                session.followUpQueries.count == 3 && session.backgroundPlanResponseText == "Primary answer" &&
                    session.followUpQueries.keys.contains { oracle.messagesSnapshot(for: $0).last?.content == "Second draft" } &&
                    session.followUpQueries.keys.filter { oracle.isSessionStreaming($0) }.count == 2
            }) else { return XCTFail("The primary did not finish alongside both open lanes") }
            XCTAssertTrue(session.isBackgroundPlanGenerating)
            XCTAssertFalse(phases.contains(.messageFinalization))
            release = true
            let reply = try await task.value
            let result = try XCTUnwrap(reply.oracleGroup)
            XCTAssertEqual(phases.filter { $0 == .messageFinalization }.count, 1)
            XCTAssertFalse(session.isBackgroundPlanGenerating)
            XCTAssertEqual(result.status, .partialFailure)
            XCTAssertEqual(result.oracleResults.map { $0.error?.code }, [nil, .timeout, .timeout])
            XCTAssertEqual(result.oracleResults.map { $0.error?.partialResponse }, [nil, "Second draft", nil])
            XCTAssertTrue(result.warnings.isEmpty)
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let membership = try XCTUnwrap(oracle.sessions.first { $0.id == reply.chatId }?.oracleGroup)
            let partial = try await oracle.chatData.loadChatSession(id: membership.members[1].chatID, for: workspace)
            let silent = try await oracle.chatData.loadChatSession(id: membership.members[2].chatID, for: workspace)
            let saved = try XCTUnwrap(partial.messages.last?.rawText)
            XCTAssertTrue(saved.hasPrefix("Second draft\n\n[RepoPrompt:"))
            XCTAssertEqual(silent.messages.map(\.isUser), [true])
            XCTAssertEqual(silent.oracleLaneOutcome?.status, .failed)
        }

        func testMCPSwitchAtPayloadPackagingCancelsBeforeCreatingChats() async throws {
            try await assertSwitchCancelsFollowUp(at: .payloadPackaging)
        }

        func testMCPSwitchWhileStreamingCancelsTheCall() async throws {
            try await assertSwitchCancelsFollowUp(at: .streaming)
        }

        func testMCPSwitchDuringGroupSettlementReturnsEveryAnswerAndUpdatesOnlyTheOriginalTab() async throws {
            let (window, session, _) = try await makeGroup(claimMCP: true)
            let manager = window.workspaceManager
            let oracle = window.oracleViewModel
            let origin = try WorkspaceSelectionIdentity(workspaceID: XCTUnwrap(manager.activeWorkspaceID), tabID: session.tabID)
            let other = manager.createWorkspace(name: UUID().uuidString, repoPaths: [], ephemeral: true)
            let destination = WorkspaceSelectionIdentity(workspaceID: other.id, tabID: session.tabID)
            let otherIndex = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == other.id })
            manager.workspaces.swapAt(0, otherIndex)
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, model in
                (UUID(), output(model.rawValue))
            }
            defer { oracle.setOraclePostPackagingTransportOverrideForTesting(nil) }

            // Settlement drains tracked autosaves before confirming the first lane's outcome.
            let observation = oracle.$sessions
                .compactMap { $0.first { $0.oracleLaneOutcome != nil } }
                .first()
                .sink { chat in
                    oracle.scheduleTrackedAutosave(for: chat) {
                        XCTAssertFalse(manager.isChatBusy)
                        let result = await manager.switchWorkspace(to: other, saveState: false)
                        XCTAssertTrue(result.didSwitch)
                        manager.setActiveChatSessionID(nil, for: origin)
                        // A lookup by tab ID alone would now find the destination first.
                        manager.workspaces[0].composeTabs.append(ComposeTabState(id: session.tabID, promptText: ""))
                    }
                }
            defer { observation.cancel() }

            let reply = try await runMCP(window, session.tabID)
            let group = try XCTUnwrap(reply.oracleGroup)
            XCTAssertEqual(group.status, .completed)
            XCTAssertEqual(group.oracleResults.map(\.response), [AIModel.gpt61SolHigh, .gpt5, .gpt54].map(\.rawValue))
            XCTAssertEqual(group.warnings, (1 ... 3).map {
                OracleGroupWarning(code: "result_not_saved", message: "No result saved for Oracle \($0).")
            })
            XCTAssertEqual(manager.activeWorkspaceID, other.id)
            XCTAssertEqual(manager.composeTab(for: origin)?.activeChatSessionID, reply.chatId)
            XCTAssertNil(try XCTUnwrap(manager.composeTab(for: destination)).activeChatSessionID)
        }

        private func assertSwitchCancelsFollowUp(at phase: ContextBuilderMCPProgressPhase) async throws {
            for additional: [AIModel] in [[], [.gpt5, .gpt54]] {
                let (window, session, _) = try await makeGroup(additional: additional, claimMCP: true)
                let manager = window.workspaceManager
                let oracle = window.oracleViewModel
                let origin = try XCTUnwrap(manager.activeWorkspaceID)
                let other = manager.createWorkspace(name: UUID().uuidString, repoPaths: [], ephemeral: true)
                var streams: [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = []
                defer {
                    streams.forEach { $0.finish() }
                    oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
                }
                oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                    let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                    streams.append(continuation)
                    if phase == .payloadPackaging {
                        continuation.finish()
                    }
                    return (UUID(), stream)
                }

                let chatsBeforeSwitch = Set(oracle.sessions.map(\.id))
                var reached = false
                let task = Task {
                    try await runMCP(window, session.tabID) { progress in
                        if phase == .payloadPackaging {
                            XCTAssertNotEqual(progress, .sessionCreationAndPersist)
                        }
                        guard progress == phase else { return }
                        reached = true
                        XCTAssertEqual(manager.activeWorkspaceID, origin)
                        XCTAssertTrue(session.isMCPControlledRun)
                        if phase == .payloadPackaging {
                            XCTAssertEqual(Set(oracle.sessions.map(\.id)), chatsBeforeSwitch)
                            let result = await manager.switchWorkspace(to: other, saveState: false)
                            XCTAssertTrue(result.didSwitch)
                        }
                    }
                }
                defer { task.cancel() }
                let oracleCount = 1 + additional.count
                if phase == .streaming {
                    guard await MCPWindowTestSupport.waitUntil({
                        reached && manager.isChatBusy && streams.count == oracleCount && session.followUpQueries.count == oracleCount &&
                            session.followUpQueries.allSatisfy { oracle.activeQueryId(for: $0.key) == $0.value && oracle.isSessionStreaming($0.key) }
                    }) else {
                        XCTFail("Expected \(oracleCount) active queries")
                        continue
                    }

                    let request = Task { await manager.requestWorkspaceSwitch(to: other, saveState: false) }
                    defer { request.cancel() }
                    guard await MCPWindowTestSupport.waitUntil({ manager.pendingSwitchConfirmation != nil }),
                          let confirmation = manager.pendingSwitchConfirmation
                    else {
                        XCTFail("No switch confirmation for \(oracleCount) Oracles")
                        continue
                    }
                    manager.resolveSwitchConfirmation(id: confirmation.id, allow: true)
                    let result = await request.value
                    XCTAssertTrue(result.didSwitch)
                    for stream in streams {
                        stream.yield(ChatStreamOutput(text: "Answer", reasoning: nil, tokens: ChatTokenInfo()))
                        stream.yield(ChatStreamOutput(text: "", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                        stream.finish()
                    }
                }

                do {
                    _ = try await task.value
                    XCTFail("The switched call returned a reply for \(oracleCount) Oracles")
                } catch is CancellationError {} catch {
                    XCTFail("Expected cancellation for \(oracleCount) Oracles, got \(error)")
                }
                XCTAssertTrue(reached)
                XCTAssertEqual(manager.activeWorkspaceID, other.id)
                XCTAssertEqual(streams.count, phase == .streaming ? oracleCount : 0)
                await oracle.drainTrackedAutosaves(for: other.id)
                let saved = try await oracle.chatData.listChatSessions(for: other)
                XCTAssertTrue(saved.isEmpty, "Found chats in the destination for \(oracleCount) Oracles")
            }
        }

        func testCancellingMCPStopsEveryFollowUpStreamAndSavesDrafts() async throws {
            try await assertStopSavesFollowUpDrafts { _, call in call.cancel() }
        }

        func testQuittingStopsEveryFollowUpStreamAndSavesDrafts() async throws {
            try await assertStopSavesFollowUpDrafts { oracle, _ in await oracle.stopAnswersForTermination() }
        }

        private func assertStopSavesFollowUpDrafts(
            by stop: @MainActor (OracleViewModel, Task<ChatSendReply, Error>) async -> Void
        ) async throws {
            let (window, session, _) = try await makeGroup()
            let oracle = window.oracleViewModel
            var streams: [UUID: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
            defer { streams.values.forEach { $0.finish() } }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, model in
                let id = UUID()
                let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                streams[id] = continuation
                continuation.yield(ChatStreamOutput(text: model.rawValue, reasoning: nil, tokens: ChatTokenInfo()))
                return (id, stream)
            }
            let task = Task { try await runMCP(window, session.tabID) }
            defer { task.cancel() }
            guard await MCPWindowTestSupport.waitUntil({
                session.followUpQueries.count == 3 && session.followUpQueries.keys.allSatisfy {
                    oracle.messagesSnapshot(for: $0).last?.content.isEmpty == false
                }
            }) else { return XCTFail("The three drafts did not start") }
            let chats = Array(session.followUpQueries.keys)
            await stop(oracle, task)
            do {
                _ = try await task.value
                XCTFail("The cancelled call returned an answer")
            } catch is CancellationError {}
            XCTAssertNil(session.generatedAnswerRoute)
            XCTAssertFalse(session.isBackgroundPlanGenerating)
            XCTAssertEqual(streams.count, 3)
            for id in streams.keys {
                let stopped = await oracle.aiQueriesService.isStreamCancelledForTesting(id)
                XCTAssertTrue(stopped)
            }
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            for id in chats {
                XCTAssertFalse(oracle.isSessionStreaming(id))
                let saved = try await oracle.chatData.loadChatSession(id: id, for: workspace)
                XCTAssertEqual(saved.messages.last?.rawText, saved.oracleGroup?.members.first { $0.chatID == id }?.modelRaw)
            }
        }

        func testSwitchedOffOraclesLeaveAPersonsPlanAndReviewToThePrimary() async throws {
            let (window, session, store) = try await makeGroup()
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
            let oracle = window.oracleViewModel
            var asked: [AIModel] = []
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, model in
                asked.append(model)
                return (UUID(), output("Answer"))
            }
            var profile = store.effectiveAgentModelsProfile(workspaceID: workspace)
            profile.additionalOraclesEnabled = false
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace, profile: profile)

            for mode in [HeadlessMode.plan, .review] {
                asked.removeAll()
                window.contextBuilderAgentViewModel.startBackgroundPlanGeneration(tabID: session.tabID, oracleViewModel: oracle, mode: mode)
                await session.backgroundPlanTask?.value
                XCTAssertNil(session.backgroundPlanError)
                XCTAssertEqual(session.backgroundPlanResponseText, "Answer")
                XCTAssertEqual(asked, [.gpt61SolHigh])
            }
            XCTAssertFalse(oracle.sessions.contains { $0.oracleGroup != nil })
        }

        func testUIReplacementLeavesTheNextTurnAloneAndPublishesOnlyTheNewFallback() async throws {
            let (window, session, store) = try await makeGroup()
            let oracle = window.oracleViewModel
            let builder = window.contextBuilderAgentViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            var streams: [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = []
            defer { streams.forEach { $0.finish() } }
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, model in
                if model == .gpt61SolHigh {
                    return (UUID(), output("First"))
                }
                let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
                streams.append(continuation)
                return (UUID(), stream)
            }
            builder.startBackgroundPlanGeneration(tabID: session.tabID, oracleViewModel: oracle)
            let old = try XCTUnwrap(session.backgroundPlanTask)
            defer { old.cancel() }
            guard await MCPWindowTestSupport.waitUntil({
                streams.count == 2 && session.followUpQueries.count == 3 && session.backgroundPlanResponseText == "First" &&
                    session.followUpQueries.keys.filter { oracle.isSessionStreaming($0) }.count == 2
            }) else { return XCTFail("The first answer did not finish") }
            let chats = Array(session.followUpQueries.keys)
            let primary = try XCTUnwrap(chats.first { !oracle.isSessionStreaming($0) })
            let later = await oracle.sendMessage("New question", sessionID: primary, overrideModel: .gpt5)
            guard await MCPWindowTestSupport.waitUntil({ streams.count == 3 }) else { return XCTFail("The later turn did not start") }
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: .init(
                planningModelRaw: "missing-model", additionalOracleModelRaws: [AIModel.gpt54.rawValue]
            ))
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] _, _ in (UUID(), output("Fallback")) }
            builder.startBackgroundPlanGeneration(tabID: session.tabID, oracleViewModel: oracle, mode: .review)
            await session.backgroundPlanTask?.value
            await old.value
            XCTAssertFalse(chats.contains { $0 != primary && oracle.isSessionStreaming($0) })
            XCTAssertEqual(oracle.activeQueryId(for: primary), try XCTUnwrap(later))
            for try await chunk in output("Later answer") {
                streams[2].yield(chunk)
            }
            streams[2].finish()
            guard await MCPWindowTestSupport.waitUntil({ !oracle.isSessionStreaming(primary) }) else { return XCTFail("The later turn did not finish") }
            XCTAssertEqual(oracle.messagesSnapshot(for: primary).last?.content, "Later answer")
            XCTAssertEqual(session.backgroundPlanResponseText, "Fallback")
            XCTAssertTrue(try XCTUnwrap(session.backgroundPlanResponsePreviewText).contains("Oracle 2"))
            let visible = try XCTUnwrap(oracle.sessions.first { $0.shortID == session.generatedAnswerRoute?.chatID })
            let saved = try await oracle.chatData.loadChatSession(id: visible.id, for: workspace)
            XCTAssertEqual(saved.messages.last?.rawText, "Fallback")
        }

        func testReviewRefusesMissingOracleAndUsesWorkspaceChoiceAtRetryLaunch() async throws {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = GlobalSettingsStore(
                defaults: defaults,
                fileStore: GlobalSettingsFileStore(fileURL: chatWorkspaceRoot.appendingPathComponent("settings.json"))
            )
            store.setPlanningModelRaw(AIModel.gpt5High.rawValue, commit: true)
            let (window, workspace, tabID) = try await makeCompositionWithComposeTab(
                workspaceName: "Review retry", settingsStore: store, prompt: "Review this change."
            )
            let oracle = window.oracleViewModel
            let builder = window.contextBuilderAgentViewModel
            window.apiSettingsViewModel.isOpenAIKeyValid = true
            var profile = AgentModelsSettingsProfile(preferredComposeModelRaw: AIModel.gpt54.rawValue)
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: profile)
            await oracle.loadSessionsFromWorkspace()
            let saved = ChatSession(
                workspaceID: workspace.id, composeTabID: tabID, name: "Previous review",
                messages: [StoredMessage(isUser: true, rawText: "Review the original.")],
                preferredAIModel: AIModel.gpt5.rawValue
            )
            let url = try await oracle.chatData.saveChatSession(saved, for: workspace)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(window.promptManager.preferredModel, AIModel.gpt5.rawValue)
            XCTAssertEqual(window.promptManager.configuredChatModelRaw(), AIModel.gpt54.rawValue)
            let chatIDs = oracle.sessions.map(\.id)
            var submissions: [AIModel] = []
            let busy = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            defer { busy.continuation.finish() }
            oracle.setOraclePostPackagingTransportOverrideForTesting { [self] message, model in
                if message.conversationMessages.last?.content.contains("Still answering") == true {
                    return (UUID(), busy.stream)
                }
                submissions.append(model)
                return (UUID(), output("Reviewed"))
            }

            builder.refreshActiveSessionBindings()
            let session = try XCTUnwrap(builder.sessions[tabID])
            session.followUpQueries[saved.id] = UUID()
            session.generatedAnswerRoute = .init(workspaceID: workspace.id, tabID: tabID, chatID: saved.shortID)
            session.backgroundPlanResponseText = "Previous review"
            session.backgroundPlanResponsePreviewText = "Previous review"
            session.operationToken = .init(id: UUID(), origin: .ui, workspaceID: workspace.id, isHeldByFollowUpOnly: true)
            builder.startBackgroundPlanGeneration(tabID: tabID, oracleViewModel: oracle, mode: .review)
            let refused = try XCTUnwrap(session.backgroundPlanTask)
            await refused.value

            XCTAssertEqual(session.backgroundPlanError, "Choose an Oracle for this follow-up.")
            XCTAssertTrue(session.followUpQueries.isEmpty)
            XCTAssertNil(session.generatedAnswerRoute)
            XCTAssertNil(session.backgroundPlanResponsePreviewText)
            XCTAssertNil(session.backgroundPlanTask)
            XCTAssertNil(session.currentFollowUpID)
            XCTAssertNil(session.operationToken)
            XCTAssertFalse(session.isBackgroundPlanGenerating)
            XCTAssertEqual(builder.effectivePrompt(for: tabID), "Review this change.")
            XCTAssertEqual(oracle.sessions.map(\.id), chatIDs)
            XCTAssertTrue(submissions.isEmpty)

            profile.planningModelRaw = AIModel.gpt61SolHigh.rawValue
            profile.additionalOracleModelRaws = Array(repeating: AIModel.gpt5.rawValue, count: 5)
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: profile)
            builder.startBackgroundPlanGeneration(tabID: tabID, oracleViewModel: oracle, mode: .review)
            let overLimit = try XCTUnwrap(session.backgroundPlanTask)
            await overLimit.value
            XCTAssertEqual(session.backgroundPlanError, "Choose at most four additional Oracles.")
            XCTAssertTrue(submissions.isEmpty)

            let occupied = try await oracle.createSession(named: "Plan", tabID: tabID, activateInUI: false, setActiveForTab: false)
            let query = await oracle.sendMessage("Still answering", sessionID: occupied.id, overrideModel: .gpt5)
            XCTAssertEqual(oracle.sessions.first { $0.id == occupied.id }?.effectiveMessageCount, 0)
            profile.additionalOracleModelRaws = nil
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: profile)
            builder.startBackgroundPlanGeneration(tabID: tabID, oracleViewModel: oracle, mode: .review)
            let retry = try XCTUnwrap(session.backgroundPlanTask)
            profile.planningModelRaw = AIModel.gpt54Low.rawValue
            store.setWorkspaceAgentModelsProfile(workspaceID: workspace.id, profile: profile)
            await retry.value
            await oracle.drainTrackedAutosaves(for: workspace.id)

            XCTAssertEqual(oracle.activeQueryId(for: occupied.id), try XCTUnwrap(query))
            await oracle.cancelStreaming(in: occupied.id)
            XCTAssertEqual(submissions, [.gpt61SolHigh])
            XCTAssertNil(session.backgroundPlanError)
            XCTAssertEqual(session.backgroundPlanResponseText, "Reviewed")
        }
    #endif

    private func makeCompositionWithComposeTab(
        workspaceName: String,
        settingsStore: GlobalSettingsStore = .shared,
        prompt: String = "",
        sendPrompt: AIQueriesService.SendPromptOverride? = nil
    ) async throws -> (composition: WindowStateComposition, workspace: WorkspaceModel, tabID: UUID) {
        let composition = WindowStateCompositionFactory.make(
            windowID: -704,
            deferredInitialAgentSystemWorkspaceRefresh: true,
            sharedMCPService: MCPService(),
            settingsStore: settingsStore,
            aiQueriesServiceFactory: { AIQueriesService(keyManager: $0, sendPromptOverride: sendPrompt) },
            loadStoredAPISettingsDataOnInit: false
        )
        addTeardownBlock { @MainActor in await composition.workspaceFilesViewModel.stopFileWatchers() }
        await composition.workspaceManager.awaitInitialized()

        let repoRoot = chatWorkspaceRoot
            .appendingPathComponent("Repository-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repoRoot, withIntermediateDirectories: true)
        let workspace = composition.workspaceManager.createWorkspace(
            name: workspaceName,
            repoPaths: [repoRoot.path],
            ephemeral: true
        )
        await composition.workspaceManager.switchWorkspace(
            to: workspace,
            saveState: false,
            reason: #function
        )

        let tabID = UUID()
        let workspaceIndex = try XCTUnwrap(
            composition.workspaceManager.workspaces.firstIndex { $0.id == workspace.id }
        )
        composition.workspaceManager.workspaces[workspaceIndex].composeTabs = [ComposeTabState(id: tabID, promptText: prompt)]
        composition.workspaceManager.workspaces[workspaceIndex].activeComposeTabID = tabID
        composition.promptManager.loadComposeTabsFromWorkspace(
            composition.workspaceManager.workspaces[workspaceIndex]
        )
        return (composition, workspace, tabID)
    }

    /// With `claimsTab`, the tab session is the one that holds an MCP claim whose answer has started.
    private func makeSettlementFixture(
        partialText: String,
        claimsTab: Bool = false
    ) async throws -> ContextBuilderTimeoutSettlementFixture {
        let (composition, workspace, tabID) = try await makeCompositionWithComposeTab(
            workspaceName: "Context Builder timeout settlement"
        )

        let created = try await composition.oracleViewModel.createSessionFromHeadlessRun(
            prompt: "Test prompt",
            response: partialText,
            model: .gpt41,
            tokenInfo: ChatTokenInfo(),
            selection: StoredSelection(),
            chatName: "Timeout test",
            chatPresetID: nil,
            tabID: tabID,
            workspaceID: workspace.id,
            setActiveForTab: true
        )
        let fileURL = try XCTUnwrap(created.session.fileURL)
        let queryID = try XCTUnwrap(created.session.messages.first(where: { !$0.isUser })?.id)
        await composition.oracleViewModel.loadChatSession(from: fileURL)

        let tabSession: ContextBuilderAgentViewModel.TabSession
        var controlToken: UUID?
        if claimsTab {
            let viewModel = composition.contextBuilderAgentViewModel
            let token = try viewModel.beginMCPControlledRun(
                forTabID: tabID, workspaceID: workspace.id, responseType: "plan", planModelName: nil
            )
            addTeardownBlock { await viewModel.clearMCPControlledRun(forTabID: tabID, controlToken: token) }
            viewModel.noteAnswerStartedForTesting(tabID: tabID, chatID: created.session.shortID)
            tabSession = try XCTUnwrap(viewModel.sessions[tabID])
            controlToken = token
        } else {
            tabSession = ContextBuilderAgentViewModel.TabSession(tabID: tabID)
        }
        tabSession.isBackgroundPlanGenerating = true
        tabSession.followUpQueries[created.session.id] = queryID
        tabSession.backgroundPlanResponseText = partialText
        tabSession.backgroundPlanResponsePreviewText = partialText
        tabSession.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
            workspaceID: workspace.id,
            tabID: tabID,
            chatID: created.session.shortID
        )
        return ContextBuilderTimeoutSettlementFixture(
            composition: composition,
            workspace: workspace,
            oracleSession: created.session,
            fileURL: fileURL,
            queryID: queryID,
            tabSession: tabSession,
            controlToken: controlToken
        )
    }
}

private struct ContextBuilderTimeoutSettlementFixture {
    let composition: WindowStateComposition
    let workspace: WorkspaceModel
    let oracleSession: ChatSession
    let fileURL: URL
    let queryID: UUID
    let tabSession: ContextBuilderAgentViewModel.TabSession
    /// The claim the tab session holds, with `claimsTab`.
    let controlToken: UUID?
}

private enum ContextBuilderTimeoutSaveTestError: Error {
    case failed
}

private actor ContextBuilderTimeoutSaveGate {
    private var isSuspended = false
    private var suspensionContinuation: CheckedContinuation<Void, Never>?
    private var waiterContinuation: CheckedContinuation<Void, Never>?

    func suspend() async {
        isSuspended = true
        waiterContinuation?.resume()
        waiterContinuation = nil
        await withCheckedContinuation { continuation in
            suspensionContinuation = continuation
        }
    }

    func waitUntilSuspended() async {
        guard !isSuspended else { return }
        await withCheckedContinuation { continuation in
            waiterContinuation = continuation
        }
    }

    func resume() {
        suspensionContinuation?.resume()
        suspensionContinuation = nil
    }
}

/// Runs the monitor with a 10 s inactivity budget against a clock the test sets. Each inactivity
/// check waits for `check(at:)`, and each method returns only after the monitor has recorded the
/// activity or finished the check, so nothing races the clock.
private final class ContextBuilderFollowUpLivenessLane {
    let clock = ContextBuilderFollowUpFinalizationTestClock()
    let cancellations = ContextBuilderFollowUpCancellationRecorder()
    let finalization = ContextBuilderFollowUpCancellationGate()
    private let activity = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream()
    // Buffered: the check task asks for its first step as soon as the monitor starts.
    private let checkSteps = AsyncStream<Void>.makeStream()
    private let recordedActivity = AsyncStream<Void>.makeStream()
    private let waitingChecks = AsyncStream<Void>.makeStream()
    private var recordedActivityIterator: AsyncStream<Void>.Iterator
    private var waitingChecksIterator: AsyncStream<Void>.Iterator
    private let deadline = ContextBuilderFollowUpLaneDeadline()
    private var deadlineTask: Task<Void, Never>?

    /// True when the deadline, not the monitor, ended the run. Cancelling a stuck monitor can still
    /// return the result it had chosen, so a test must reject a run the deadline ended.
    var deadlineExpired: Bool {
        deadline.expired
    }

    init() {
        recordedActivityIterator = recordedActivity.stream.makeAsyncIterator()
        waitingChecksIterator = waitingChecks.stream.makeAsyncIterator()
    }

    deinit {
        deadlineTask?.cancel()
        activity.continuation.finish()
        checkSteps.continuation.finish()
    }

    /// Starts the monitor and returns once its first inactivity check is waiting.
    func start(partialText: String) async -> Task<ContextBuilderFollowUpFinalizationResult, Error> {
        let clock = clock
        let cancellations = cancellations
        let finalization = finalization
        let activityEvents = activity.stream
        let checkSteps = checkSteps.stream
        let recordedActivity = recordedActivity.continuation
        let waitingChecks = waitingChecks.continuation
        let deadline = deadline
        let monitor = Task {
            // A monitor that has ended can't acknowledge anything; finishing the acknowledgements
            // ends the test's wait instead of hanging it.
            defer {
                deadline.settle()
                recordedActivity.finish()
                waitingChecks.finish()
            }
            return try await ContextBuilderFollowUpFinalizationMonitor.wait(
                activityEvents: activityEvents,
                configuration: ContextBuilderFollowUpFinalizationConfiguration(
                    overallTimeout: 1000,
                    inactivityTimeout: 10,
                    checkInterval: 1
                ),
                clock: { clock.now() },
                sleep: { _ in
                    waitingChecks.yield()
                    // Cancellation ends the wait for a step, as it ends a real sleep.
                    var steps = checkSteps.makeAsyncIterator()
                    guard await steps.next() != nil else {
                        throw CancellationError()
                    }
                },
                waitForFinalization: {
                    try await finalization.wait()
                },
                partialResponse: {
                    partialText
                },
                cancelStreaming: {
                    await cancellations.record()
                },
                reportActivity: { _, _ in
                    recordedActivity.yield()
                }
            )
        }
        // A broken monitor can stop acknowledging without ending. The deadline ends the test's
        // waits and cancels the monitor, so the test fails instead of hanging the run.
        deadlineTask = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, deadline.expire() else { return }
            recordedActivity.finish()
            waitingChecks.finish()
            monitor.cancel()
        }
        _ = await waitingChecksIterator.next()
        return monitor
    }

    /// Delivers stream activity at `time`; false when the monitor ended, or the lane's deadline
    /// passed, before the monitor recorded it.
    func deliverActivity(at time: TimeInterval) async -> Bool {
        clock.set(to: time)
        activity.continuation.yield(OracleMessageLifecycleActivityEvent(kind: .streamActivity))
        return await recordedActivityIterator.next() != nil
    }

    /// Runs one inactivity check at `time`; true when the monitor survived it and waits for the
    /// next check, false when the monitor ended or the lane's deadline passed.
    func check(at time: TimeInterval) async -> Bool {
        clock.set(to: time)
        checkSteps.continuation.yield()
        return await waitingChecksIterator.next() != nil
    }
}

/// Decides, under one lock, whether the monitor settled before the lane's deadline expired.
private final class ContextBuilderFollowUpLaneDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var didExpire = false

    var expired: Bool {
        lock.withLock { didExpire }
    }

    func settle() {
        lock.withLock { settled = true }
    }

    /// Returns false when the monitor has already settled.
    func expire() -> Bool {
        lock.withLock {
            guard !settled else { return false }
            didExpire = true
            return true
        }
    }
}

private final class ContextBuilderFollowUpFinalizationTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        value += interval
        lock.unlock()
    }

    func set(to time: TimeInterval) {
        lock.lock()
        value = time
        lock.unlock()
    }
}

private actor ContextBuilderFollowUpCancellationRecorder {
    private var cancellationCount = 0

    func record() {
        cancellationCount += 1
    }

    func count() -> Int {
        cancellationCount
    }
}

/// Holds a follow-up's finalization until the test resolves it or the waiting task is cancelled.
private final class ContextBuilderFollowUpCancellationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var cancelledBeforeWait = false
    private var response: String?

    func resolve(_ response: String) {
        lock.lock()
        self.response = response
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async throws -> String {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if cancelledBeforeWait || response != nil {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            cancelledBeforeWait = true
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume()
        }
        try Task.checkCancellation()
        return lock.withLock { response } ?? "unexpected completion"
    }
}
