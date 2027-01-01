import Foundation
import MCP
@testable import RepoPromptApp
import XCTest

#if DEBUG
    /// Polls `condition` until it holds or `seconds` elapse and reports whether it held. Every
    /// bounded wait in the startup suites goes through here, so a start that never settles fails
    /// the test instead of hanging the suite.
    @MainActor
    func startupTestWaitBounded(seconds: TimeInterval = 5, until condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() {
                return true
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return condition()
    }

    /// Waits until `condition` holds, as a test step: when it doesn't hold within `seconds`, the
    /// step fails at the caller and throws.
    @MainActor
    func startupTestEventually(
        seconds: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        struct ConditionTimeout: Error {}
        if await startupTestWaitBounded(seconds: seconds, until: condition) {
            return
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
        throw ConditionTimeout()
    }

    /// Makes the run look stalled until the watchdog acts on it. The watchdog confirms a first late
    /// probe with a second one before it does.
    @MainActor
    func startupTestLetWatchdogRecover(_ session: AgentModeViewModel.TabSession) async throws {
        session.codexWatchdogState.lastProgressAt = .distantPast
        try await startupTestEventually { session.codexWatchdogState.lastAmbiguousProbeFingerprint != nil }
        session.codexWatchdogState.suppressUntil = nil
        session.codexWatchdogState.lastProgressAt = .distantPast
    }

    /// Runs `operation` in its own task and returns a flag set when it finishes, so the caller can
    /// bound its wait for work that may never finish. The operation stays registered with
    /// `tracking` until it finishes, so that owner's teardown can cancel one a timed-out wait left
    /// behind.
    @MainActor
    func startupTestRunTracked(
        _ operation: @escaping @MainActor () async -> Void,
        in tracking: StartupTestTrackedOperations
    ) -> StartupTestCompletionFlag {
        startupTestRunTracked(operation, in: tracking, alsoCancelling: nil)
    }

    /// `alsoCancelling` runs wherever the tracked task is cancelled, so a join can cancel the task
    /// it joins, not just the task doing the joining. Without `tracking`, the caller's own bounded
    /// wait is what cancels an operation that does not finish.
    @MainActor
    private func startupTestRunTracked(
        _ operation: @escaping @MainActor () async -> Void,
        in tracking: StartupTestTrackedOperations?,
        alsoCancelling cancelJoined: (() -> Void)?
    ) -> StartupTestCompletionFlag {
        let finished = StartupTestCompletionFlag()
        let id = UUID()
        let task = Task { @MainActor [weak tracking] in
            await operation()
            finished.value = true
            tracking?.unfinished[id] = nil
        }
        finished.cancel = {
            task.cancel()
            cancelJoined?()
        }
        if !finished.value {
            tracking?.unfinished[id] = finished.cancel
        }
        return finished
    }

    @MainActor
    final class StartupTestCompletionFlag {
        var value = false
        fileprivate(set) var cancel: () -> Void = {}
    }

    /// A count a test hook increments, read by the test as it waits.
    @MainActor
    final class StartupTestCounter {
        var value = 0
    }

    /// One owner's tracked operations that have not finished yet, by how to cancel them. Each
    /// fixture owns its own, so one teardown never cancels work another owner registered.
    @MainActor
    final class StartupTestTrackedOperations {
        fileprivate var unfinished: [UUID: () -> Void] = [:]

        /// Cancels every operation this owner tracks that is still running.
        func cancelUnfinished() {
            let cancellations = unfinished.values
            unfinished.removeAll()
            cancellations.forEach { $0() }
        }
    }

    /// Awaits `operation` for at most `seconds` and reports it as unfinished otherwise, so a
    /// teardown step stuck on a start that never settled fails instead of hanging the suite.
    @MainActor
    func startupTestAwaitBounded(
        _ failureMessage: String,
        seconds: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        let finished = startupTestRunTracked(operation, in: nil, alsoCancelling: nil)
        let didFinish = await startupTestWaitBounded(seconds: seconds) { finished.value }
        if !didFinish {
            finished.cancel()
        }
        XCTAssertTrue(didFinish, failureMessage, file: file, line: line)
    }

    /// Joins `task` for at most `seconds` and reports whether it finished. A timed-out join, or one
    /// teardown finds unfinished, cancels `task` itself; the wait stays bounded even if `task`
    /// ignores cancellation.
    @MainActor
    @discardableResult
    func startupTestJoinBounded(
        _ task: Task<some Any, Never>,
        _ failureMessage: String = "the joined task did not finish",
        seconds: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Bool {
        let finished = startupTestRunTracked({
            _ = await task.value
        }, in: nil, alsoCancelling: {
            task.cancel()
        })
        let didFinish = await startupTestWaitBounded(seconds: seconds) { finished.value }
        if !didFinish {
            finished.cancel()
        }
        XCTAssertTrue(didFinish, failureMessage, file: file, line: line)
        return didFinish
    }

    /// Joins `task` as a test step, failing the step at the caller when it does not finish.
    @MainActor
    func startupTestJoin(
        _ task: Task<some Any, Never>?,
        seconds: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        guard let task else { return }
        guard await startupTestJoinBounded(
            task,
            "Timed out joining a task",
            seconds: seconds,
            file: file,
            line: line
        ) else { throw StartupTestJoinTimeout() }
    }

    struct StartupTestJoinTimeout: Error {}

    /// Runs `operation` against `fixture` and waits at most `seconds` for it, failing at the caller
    /// when it does not finish. An operation that times out stays tracked by the fixture, whose
    /// teardown cancels it.
    @MainActor
    func startupTestSettle(
        on fixture: StartupTestSessionFixture,
        seconds: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: @escaping @MainActor () async -> Void
    ) async throws {
        struct SettleTimeout: Error {}
        let finished = startupTestRunTracked(operation, in: fixture.cleanup.trackedOperations)
        if await startupTestWaitBounded(seconds: seconds, until: { finished.value }) {
            return
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
        throw SettleTimeout()
    }

    /// A view model whose provider startup goes through `readiness` and `controller`, and, when
    /// `claude` is given, whose Claude-compatible runs use that recorder's runtimes and count as
    /// available without an installed CLI. `idle`, when given, supplies the idle timers' clock and
    /// setting, and Claude's MCP queries. `codexControllers`, when given, makes a new Codex controller
    /// for each start in place of `controller`. `acpProvider`, when given, serves every ACP start, and
    /// ACP agents count as available.
    @MainActor
    func startupTestMakeViewModel(
        storageRoot: URL,
        readiness: StartupTestGatedReadiness,
        controller: StartupTestCodexController,
        codexControllers: StartupTestCodexControllerRecorder? = nil,
        claude: StartupTestClaudeRecorder? = nil,
        idle: StartupTestIdleEnvironment? = nil,
        acpProvider: (any ACPAgentProvider)? = nil,
        claudeSteeringDeliveryTimeoutSeconds: TimeInterval? = nil
    ) -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: storageRoot.path,
            testWorkspaceDirectory: storageRoot,
            codexControllerFactory: { runID, _, _, _, _, _ in
                codexControllers.map { recorder in MainActor.assumeIsolated { recorder.makeController(runID: runID) } }
                    ?? controller
            },
            claudeControllerFactory: claude.map { recorder in
                { runID, _, _, launchSettings in
                    MainActor.assumeIsolated { recorder.makeRuntime(runID: runID, launchSettings: launchSettings) }
                }
            },
            acpProviderFactory: { agent, modelString in
                if let acpProvider {
                    return acpProvider
                }
                return try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: modelString)
            },
            mcpServerEnabler: { await readiness.enter() },
            testIdleProviderShutdownMinutes: idle.map { idle in
                { MainActor.assumeIsolated { idle.idleMinutes } }
            },
            testIdleClock: idle?.clock.idleClock,
            testClaudeActiveMCPToolQuery: idle.map { idle in
                { runID in MainActor.assumeIsolated { idle.runIDsWithActiveMCPTools.contains(runID) } }
            },
            testClaudeActiveAgentRunWaitQuery: idle.map { idle in
                { runID in MainActor.assumeIsolated { idle.runIDsWithActiveChildWaits.contains(runID) } }
            },
            testClaudeSteeringDeliveryTimeoutSeconds: claudeSteeringDeliveryTimeoutSeconds
        )
        if claude != nil || acpProvider != nil {
            viewModel.test_agentAvailabilityForRunOverride = { _ in true }
        }
        return viewModel
    }

    /// Makes a new Codex controller for each start and records, in order, when each was created and
    /// when each finished shutting down.
    @MainActor
    final class StartupTestCodexControllerRecorder {
        enum Event: Equatable {
            case created(controller: Int)
            case shutdownFinished(controller: Int)
        }

        private(set) var controllers: [StartupTestCodexController] = []
        /// The process run ID each controller was created for, in creation order.
        private(set) var runIDs: [UUID] = []
        private(set) var events: [Event] = []
        /// When set, every controller's `shutdown()` waits for it.
        var shutdownHold: StartupTestHeldGate?
        /// Prepares each controller made from now on, before its start.
        var configure: (StartupTestCodexController) -> Void = { _ in }
        /// The `scriptedStarts` of each controller made from now on, in creation order.
        var scriptedStartsByController: [[StartupTestCodexController.ScriptedStart]] = []

        func makeController(
            runID: UUID,
            using controller: StartupTestCodexController? = nil
        ) -> StartupTestCodexController {
            let index = controllers.count
            let controller = controller ?? StartupTestCodexController(gatesStartup: false)
            if !scriptedStartsByController.isEmpty {
                controller.scriptedStarts = scriptedStartsByController.removeFirst()
            }
            configure(controller)
            controller.shutdownHold = { [weak self] in self?.shutdownHold }
            controller.onShutdownFinished = { [weak self] in
                self?.events.append(.shutdownFinished(controller: index))
            }
            controllers.append(controller)
            runIDs.append(runID)
            events.append(.created(controller: index))
            return controller
        }
    }

    /// Submits `text` to `session` the way `mcpDispatchInstruction` submits an instruction that
    /// starts a run: as the dispatch of the MCP start that owns the session's pending start, if
    /// one does. `agent_run start` raises that pending start before its dispatch, and it refuses
    /// every other submission, so a test modeling the start submits this way.
    @MainActor
    func startupTestSubmitAsMCPDispatch(
        _ text: String,
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession
    ) -> AgentModeViewModel.UserTurnSubmissionResult {
        viewModel.submitUserTurn(
            text: text,
            tabID: session.tabID,
            origin: .mcpDispatch(pendingStartOwner: session.mcpPendingStartOwner)
        )
    }

    /// A Codex session that has loaded its persisted state, ready to take a submission.
    @MainActor
    func startupTestCodexSession(tabID: UUID = UUID()) -> AgentModeViewModel.TabSession {
        let session = AgentModeViewModel.TabSession(tabID: tabID)
        session.hasLoadedPersistedState = true
        session.selectedAgent = .codexExec
        return session
    }

    @MainActor
    extension AgentTabSession {
        /// Queues a follow-up typed as `text`. It has no transcript row, only `itemID` when its
        /// estimate matters.
        func startupTestQueueFollowUp(_ text: String, itemID: UUID? = nil) {
            pendingInstructions.append(AgentQueuedInstruction(
                text: text,
                messages: [startupTestMessage(text, itemID: itemID)]
            ))
        }

        /// A message typed as `text` in the conversation the session shows.
        func startupTestMessage(
            _ text: String,
            itemID: UUID? = nil,
            taggedFiles: [AgentTaggedFileAttachment] = []
        ) -> AgentQueuedInstruction.Message {
            .init(
                optimisticUserItemID: itemID,
                draftText: text,
                attachments: [],
                taggedFileAttachments: taggedFiles,
                isFromAgentRun: false,
                binding: persistentSessionBindingIdentity,
                workflowSelection: nil
            )
        }
    }

    /// A prompt manager whose workspace is a folder under `storageRoot` with `files`, by relative path.
    @MainActor
    func startupTestMakePromptManager(storageRoot: URL, files: [String: String]) async throws -> PromptViewModel {
        let root = storageRoot.appendingPathComponent("workspace-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, content) in files {
            try content.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(),
            apiSettingsViewModel: APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            ),
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        _ = try await prompt.workspaceFileContextStore.loadRoot(path: root.path)
        return prompt
    }

    /// What a startup test hands to fixture teardown: releases and gates it holds, the starts and
    /// tasks to join once those are released, and steps that must wait until everything has
    /// settled.
    @MainActor
    final class StartupTestCleanup {
        var releases: [@MainActor () -> Void] = []
        var heldGates: [StartupTestHeldGate] = []
        var tickets: [AgentRunStartupTicket] = []
        var afterStartsSettle: [@MainActor () async -> Void] = []
        /// Operations a test runs against this fixture that may outlive a timed-out wait.
        let trackedOperations = StartupTestTrackedOperations()
        fileprivate private(set) var taskJoins: [@MainActor () async -> Void] = []

        /// Joins `task` at teardown after the releases and ticket joins, cancelling it if the
        /// bounded join times out.
        func join(_ task: Task<some Any, Never>) {
            taskJoins.append {
                await startupTestJoinBounded(task, "a test task did not finish during teardown")
            }
        }
    }

    /// A live view-model session driven by gated readiness and a recording Codex controller. Each
    /// suite builds the view model and session it needs; subclasses add suite-specific controls.
    @MainActor
    class StartupTestSessionFixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let sessionID = UUID()
        let readiness: StartupTestGatedReadiness
        let controller: StartupTestCodexController
        let cleanup = StartupTestCleanup()

        var tabID: UUID {
            session.tabID
        }

        var errorTexts: [String] {
            session.items.filter { $0.kind == .error }.map(\.text)
        }

        /// Installs `session` as the view model's live session for its tab.
        init(
            viewModel: AgentModeViewModel,
            session: AgentModeViewModel.TabSession,
            readiness: StartupTestGatedReadiness,
            controller: StartupTestCodexController
        ) {
            self.viewModel = viewModel
            self.session = session
            self.readiness = readiness
            self.controller = controller
            viewModel.test_installLiveSession(session)
        }

        /// Submits a turn into the inactive session and returns the startup ticket the submission
        /// installed; teardown joins its start. A session under MCP control receives it as the
        /// controller's dispatch, the way `agent_run` starts it; any other session as a manual turn.
        func submit(_ text: String) throws -> AgentRunStartupTicket {
            let result = session.mcpControlContext == nil
                ? viewModel.submitUserTurn(text: text, tabID: tabID)
                : submitAsMCPDispatch(text)
            XCTAssertEqual(result, .submitted)
            let ticket = try XCTUnwrap(session.unresolvedStartupTicket)
            cleanup.tickets.append(ticket)
            return ticket
        }

        /// Submits `text` as the MCP dispatch of the start that owns the session's pending start, if
        /// one does. On Codex, a dispatch arriving while another start is pending queues behind it.
        func submitAsMCPDispatch(_ text: String) -> AgentModeViewModel.UserTurnSubmissionResult {
            startupTestSubmitAsMCPDispatch(text, viewModel: viewModel, session: session)
        }

        /// Puts the session under MCP control, as `agent_run` does; `startPending` raises the
        /// queued-start flag `agent_run start` raises, owned by that start so its own dispatch is
        /// admitted. Teardown deactivates it once starts settle.
        @discardableResult
        func activateMCPControl(startPending: Bool = true) async throws -> AgentRunSessionStore.Registration {
            let registration = try await startupTestActivateMCPControl(
                viewModel: viewModel,
                session: session,
                sessionID: sessionID,
                startPending: startPending,
                pendingStartOwner: startPending ? UUID() : nil
            )
            let viewModel = viewModel
            let sessionID = sessionID
            cleanup.afterStartsSettle.append {
                await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
            }
            return registration
        }

        /// Ends the owning start's hold on the pending-start flag without submitting, as an
        /// `agent_run start` whose dispatch never reached the session does; the flag stays raised
        /// until it expires.
        func releasePendingStartOwnership() {
            if let owner = session.mcpPendingStartOwner {
                session.releaseMCPPendingStartOwnership(owner)
            }
        }

        /// Let the barrier prepare the real teardown at publication, then hold its async work.
        func holdAttemptCleanup() throws -> @MainActor () async throws -> Void {
            let resources = try XCTUnwrap(session.runAttemptTerminalResources)
            let hold = StartupTestHeldGate()
            cleanup.heldGates.append(hold)
            var finished = false
            session.installRunAttemptTerminalResources(ownership: resources.ownership) { state in
                let teardown = resources.claim(for: resources.ownership, terminalState: state)
                return {
                    await hold.wait()
                    await teardown?()
                    finished = true
                }
            }
            return {
                try await startupTestEventually { hold.isWaiting }
                hold.release()
                try await startupTestEventually { finished }
            }
        }

        /// Claude and ACP should both use the conversation ID in the saved chat.
        func openChatWithSavedProviderID(in directory: URL, providerSessionID: String) async throws {
            let run = try XCTUnwrap(session.agentTask)
            let finishCleanup = try holdAttemptCleanup()
            let stop = Task { [viewModel, tabID] in
                await viewModel.cancelAgentRun(tabID: tabID, completion: .terminalTeardownCompleted)
            }
            cleanup.join(stop)
            try await startupTestEventually { self.session.runState == .cancelled && !self.session.terminalCommitInProgress }
            try await openSavedChat(in: directory, providerSessionID: providerSessionID)
            XCTAssertEqual(session.providerSessionID, providerSessionID)
            try await finishCleanup()
            try await startupTestJoin(stop, seconds: 15)
            try await startupTestJoin(run)
        }

        @discardableResult
        func openSavedChat(
            in directory: URL,
            providerSessionID: String? = nil,
            codexConversationID: String? = nil
        ) async throws -> WorkspaceModel {
            let workspace = WorkspaceModel(name: "Saved chats", repoPaths: [], customStoragePath: directory)
            let chat = AgentSession(
                workspaceID: workspace.id,
                composeTabID: tabID,
                transcript: codexConversationID.map { _ in
                    AgentTranscriptIO.buildTranscript(from: [.user("saved message", sequenceIndex: 0)], terminalState: .completed)
                },
                agentKind: session.selectedAgent.rawValue,
                agentModel: session.selectedModelRaw,
                providerSessionID: providerSessionID,
                codexConversationID: codexConversationID
            )
            try await startupTestSettle(on: self) { [viewModel, tabID] in
                do {
                    _ = try await viewModel.test_dataService.saveAgentSession(chat, for: workspace)
                } catch {
                    return XCTFail("Saving the chat failed: \(error)")
                }
                let result = await viewModel.activateRoutedAgentSession(tabID: tabID, sessionID: chat.id, workspace: workspace)
                XCTAssertEqual(result, .ready)
            }
            XCTAssertEqual(session.activeAgentSessionID, chat.id)
            return workspace
        }

        /// Completes the active native turn as the app-server reports it: started, then completed.
        func completeActiveTurn(turnID: String?, on source: StartupTestCodexController? = nil) async throws {
            let coordinator = viewModel.test_codexCoordinator
            let controller = source ?? controller
            await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: turnID), session: session, sourceController: controller)
            await coordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: turnID, status: .completed),
                session: session,
                sourceController: controller
            )
        }

        /// Waits until the teardown of the session's last run is done. That run has ended, so the
        /// Stop only waits.
        func awaitLastRunTeardown() async throws {
            try await startupTestSettle(on: self) { [viewModel, tabID] in
                await viewModel.cancelAgentRun(tabID: tabID, completion: .terminalTeardownCompleted)
            }
        }

        /// Waits until the session's run has ended and its terminal has committed, and fails unless
        /// it completed.
        func awaitCompletedTurn() async throws {
            try await startupTestEventually(seconds: 15) {
                !self.session.runState.isActive
                    && self.session.activeRunOwnership == nil
                    && !self.session.terminalCommitInProgress
            }
            XCTAssertEqual(session.runState, .completed, "errors: \(errorTexts)")
        }

        /// Every gate is released before anything is awaited, and every await is bounded, so a
        /// test that fails while a start is held reports it instead of hanging teardown.
        func tearDown() async {
            readiness.releaseAll(ready: false)
            controller.releaseStartup()
            cleanup.releases.forEach { $0() }
            cleanup.heldGates.forEach { $0.release() }
            let viewModel = viewModel
            let tabID = tabID
            let liveSession = viewModel.session(for: tabID)
            if liveSession.runState.isActive || liveSession.unresolvedStartupTicket != nil {
                await startupTestAwaitBounded("fixture teardown cancellation did not finish") {
                    await viewModel.cancelAgentRun(tabID: tabID)
                }
            }
            for ticket in cleanup.tickets {
                guard let task = ticket.task else { continue }
                await startupTestJoinBounded(task, "a held start did not finish during teardown")
            }
            for join in cleanup.taskJoins {
                await join()
            }
            for step in cleanup.afterStartsSettle {
                await startupTestAwaitBounded("a cleanup step did not finish during teardown", step)
            }
            cleanup.trackedOperations.cancelUnfinished()
            await StartupTestClaudeRecorder.clearProcessIDs()
        }
    }

    /// Records every terminal revision handed to publication, then publishes it normally. Opt-in:
    /// a suite that asserts on publications installs one on its view model.
    @MainActor
    final class StartupTestPublicationRecorder {
        private(set) var revisions: [AgentRunTerminalCommitRevision] = []
        /// When set, each publication waits for it after it is recorded.
        var hold: StartupTestHeldGate?

        func install(on viewModel: AgentModeViewModel) {
            viewModel.test_setTerminalPublicationOverride { [weak self, weak viewModel] revision, successorKind, session in
                guard let self, let viewModel else { return .rejected(reason: "fixture released") }
                revisions.append(revision)
                if let hold {
                    await hold.wait()
                }
                viewModel.test_setTerminalPublicationOverride(nil)
                defer { install(on: viewModel) }
                return await viewModel.test_publishTerminalCommit(revision, successorKind: successorKind, for: session)
            }
        }
    }

    /// Written out instead of read from the app, so that a changed wording fails the tests.
    let startupTestProcessEndedMessage =
        "Codex's process ended before it finished. The conversation is kept. Send a message to continue."

    /// What a request gets when Codex's process exits, with the last text that the process wrote.
    func startupTestProcessExit(lastOutput: String) -> CodexAppServerClient.ClientError {
        .processExited(.init(
            executablePath: "/usr/local/bin/codex",
            launchDirectory: "/tmp",
            pid: 4242,
            status: .exited(code: 1),
            stderrTail: Data(lastOutput.utf8),
            stderrWasTruncated: false,
            stderrWasSettled: true
        ))
    }

    /// Gives `session` prior Codex history whose saved thread needs a reconnect, as a restored or
    /// previously used session has; `nil` identifiers model a saved thread missing them.
    @MainActor
    func startupTestInstallSavedCodexHistory(
        on session: AgentModeViewModel.TabSession,
        conversationID: String?,
        rolloutPath: String?
    ) {
        session.setItemsSilently(
            [
                .user("earlier", sequenceIndex: 0),
                .assistant("earlier reply", sequenceIndex: 1)
            ],
            reason: .persistedSessionHydration
        )
        session.nextSequenceIndex = 2
        session.codexConversationID = conversationID
        session.codexRolloutPath = rolloutPath
        session.codexNeedsReconnect = true
    }

    /// Installs what a cold restore of a saved session installs: the persisted run state after
    /// cold-restore normalization, and the transcript built from the saved items under that state.
    @MainActor
    func startupTestInstallRestoredState(
        on session: AgentModeViewModel.TabSession,
        items: [AgentChatItem],
        persistedRunState: AgentSessionRunState?
    ) {
        let runState = AgentSessionRestoreSupport.normalizeColdRestoredRunState(persistedRunState)
        let transcript = AgentTranscriptIO.buildTranscript(
            from: items,
            terminalState: runState,
            nextSequenceIndex: items.count,
            policy: .liveSession(hidePendingQuestionToolCall: false)
        )
        session.setItemsSilently(AgentTranscriptIO.workingSourceItems(from: transcript), reason: .persistedSessionHydration)
        session.transcript = transcript
        session.nextSequenceIndex = transcript.nextSequenceIndex
        session.hasLoadedPersistedState = true
        session.runState = runState
    }

    /// Puts `session` under MCP control, as `agent_run` does; `startPending` raises the queued-start
    /// flag an `agent_run start` raises.
    @MainActor
    @discardableResult
    func startupTestActivateMCPControl(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession,
        sessionID: UUID,
        startPending: Bool,
        pendingStartOwner: UUID? = nil
    ) async throws -> AgentRunSessionStore.Registration {
        session.testInstallPersistentSessionBinding(sessionID: sessionID)
        return try await viewModel.mcpActivateControlContext(
            forTabID: session.tabID,
            sessionID: sessionID,
            originatingConnectionID: UUID(),
            startPending: startPending,
            pendingStartOwner: pendingStartOwner,
            markSessionAsMCPOriginated: true,
            requireInactiveRunState: true
        ).registration
    }

    /// A Claude permission request for a command, as the controller reports one.
    func startupTestClaudeApprovalRequest(id: String) -> AgentApprovalRequest {
        AgentApprovalRequest(
            requestID: .claudeControl(id),
            method: "can_use_tool",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "item",
            reason: nil,
            command: nil,
            cwd: nil,
            grantRoot: nil,
            proposedExecpolicyAmendmentJSON: nil,
            details: []
        )
    }

    /// Counts the Claude-compatible runtimes a view model creates, their session starts, the
    /// messages sent to them, and their shutdowns, and answers their idle probes.
    @MainActor
    final class StartupTestClaudeRecorder {
        /// A runtime lifecycle step, by the runtime's index in `runtimes`, in the order it happened.
        enum Event: Equatable {
            case created(runtime: Int)
            case sessionStarted(runtime: Int)
            case messageSent(runtime: Int)
            case shutdownFinished(runtime: Int)
        }

        /// A control call a runtime received, in the order its runtimes received them.
        enum Control: Equatable {
            case permissionAnswered(requestID: String, decision: AgentApprovalDecision)
            case interrupt
        }

        /// Whether the task running a shutdown was cancelled when it began and when it finished.
        struct ShutdownObservation: Equatable {
            let runtime: Int
            let cancelledAtStart: Bool
            let cancelledAtFinish: Bool
        }

        /// A model ID, with its effort, that a running process was told to use.
        struct AppliedModel: Equatable {
            let runtime: Int
            let model: String?
        }

        private(set) var appliedModels: [AppliedModel] = []
        private(set) var runtimes: [StartupTestClaudeRuntime] = []
        /// The process run ID each runtime was created for, in creation order.
        private(set) var runtimeRunIDs: [UUID] = []
        /// The launch settings each runtime was created with, in creation order.
        private(set) var launchSettings: [ClaudeAgentModeCoordinator.ControllerLaunchSettings?] = []
        /// How many connection policies were pending for the run at each process start, in order. It
        /// counts the starts `failingStarts` failed, and not a `startOrResume` on a running process,
        /// which starts nothing.
        private(set) var pendingPoliciesAtProcessStarts: [Int] = []
        /// Whether a process start uses up the run's pending policies, as its MCP helper does when it
        /// connects.
        var processStartsUsePolicies = true
        /// Each runtime's made-up process ID, above any ID macOS gives a process. It's registered for
        /// the run from a process start until the runtime's `shutdown()` finishes, as the real
        /// controller registers its process.
        private var processIDs: [pid_t] = []
        private static var lastProcessID: pid_t = 1_000_000
        private static var registeredProcessIDs: Set<pid_t> = []
        /// Session starts, counting the ones `failingStarts` failed.
        private(set) var sessionStarts = 0
        /// The resume target of each session start, `nil` for a fresh start.
        private(set) var sessionStartTargets: [String?] = []
        /// Errors the next session starts throw, one per start in order, after the start is recorded.
        var failingStarts: [NativeAgentRuntimeControllerError] = []
        private(set) var sentMessages: [String] = []
        /// The delivery of each sent message, in send order.
        private(set) var sentDeliveries: [NativeAgentRuntimeMessageDelivery] = []
        /// The provider turn each sent message started, in send order.
        private(set) var sentTurnIDs: [UUID] = []
        /// What every runtime reports as `steeringSupport`, and what a `.duringReply` send checks
        /// when it writes.
        var steeringSupport: NativeAgentRuntimeSteeringSupport = .interruptOnly
        /// When set, a runtime's `steeringSupport` waits for it before answering.
        var steeringSupportHold: StartupTestHeldGate?
        /// Events the next send emits after its write and before it registers the input, as Claude
        /// Code output that reaches the controller while the input is being written.
        var eventsDuringNextSend: [NativeAgentRuntimeEvent] = []
        /// When set, every send waits for it before writing.
        var sendHold: StartupTestHeldGate?
        /// Errors the next sends throw after `sendHold`, one per send in order, as failed writes.
        var failingSends: [NativeAgentRuntimeControllerError] = []
        /// For each model and effort reconcile, how many messages had been sent before it.
        private(set) var reconcileSentMessageCounts: [Int] = []
        /// Errors the next reconciles throw, one per reconcile in order.
        var failingReconciles: [NativeAgentRuntimeControllerError] = []
        /// What `interruptTurn(reason:)` reports.
        var interruptOutcome: NativeAgentRuntimeInterruptOutcome = .noTurnInFlight
        /// When set, a runtime's process exits and its event stream ends as it answers an interrupt.
        var exitsWhenInterrupted = false
        /// The runtimes that report a turn in flight, by index.
        private var runtimesWithTurnInFlight: Set<Int> = []
        /// What the newest runtime's `hasTurnInFlight` reports, read once `turnInFlightHold` is
        /// released. A runtime made later has no turn in flight until this is set again.
        var reportsTurnInFlight: Bool {
            get { runtimesWithTurnInFlight.contains(runtimes.count - 1) }
            set {
                if newValue {
                    runtimesWithTurnInFlight.insert(runtimes.count - 1)
                } else {
                    runtimesWithTurnInFlight.remove(runtimes.count - 1)
                }
            }
        }

        /// When set, `hasTurnInFlight` waits for it before answering.
        var turnInFlightHold: StartupTestHeldGate?
        private(set) var controls: [Control] = []
        /// Event streams the runtimes opened to replace one, not counting each runtime's first.
        private(set) var eventStreamsReopened = 0
        /// Gates a runtime's `ensureEventsStreamReady()` waits for, by the runtime's index.
        var eventSetupHolds: [Int: StartupTestHeldGate] = [:]
        private(set) var events: [Event] = []
        private(set) var shutdownsStarted = 0
        private(set) var shutdownObservations: [ShutdownObservation] = []
        /// What `idleProbe()` reports for a turn in flight, read once the probe is released.
        var probeReportsTurnInFlight = false
        /// What `idleProbe()` reports for live background tasks, read once the probe is released.
        var probeReportsLiveBackgroundTasks = false
        /// When set, `idleProbe()` waits for it before answering.
        var probeHold: StartupTestHeldGate?
        /// When set, `shutdown()` waits for it after it begins.
        var shutdownHold: StartupTestHeldGate?

        var runtimesCreated: Int {
            runtimes.count
        }

        func makeRuntime(
            runID: UUID,
            launchSettings: ClaudeAgentModeCoordinator.ControllerLaunchSettings? = nil
        ) -> StartupTestClaudeRuntime {
            let index = runtimes.count
            let runtime = StartupTestClaudeRuntime(recorder: self, index: index)
            runtimes.append(runtime)
            runtimeRunIDs.append(runID)
            self.launchSettings.append(launchSettings)
            Self.lastProcessID += 1
            processIDs.append(Self.lastProcessID)
            events.append(.created(runtime: index))
            return runtime
        }

        /// How many connection policies are pending for `runID`.
        func pendingPolicyCount(runID: UUID) async -> Int {
            await ServerNetworkManager.shared
                .debugPendingPolicySnapshot(for: AgentProviderKind.claudeMCPClientID)
                .count { $0.runID == runID }
        }

        fileprivate func recordAppliedModel(_ model: String?, runtime: Int) {
            appliedModels.append(.init(runtime: runtime, model: model))
        }

        fileprivate func recordProcessStart(runtime: Int) async {
            let runID = runtimeRunIDs[runtime]
            await pendingPoliciesAtProcessStarts.append(pendingPolicyCount(runID: runID))
            Self.registeredProcessIDs.insert(processIDs[runtime])
            await ServerNetworkManager.shared.registerExpectedAgentPID(
                processIDs[runtime],
                for: AgentProviderKind.claudeMCPClientID,
                runID: runID
            )
            if processStartsUsePolicies {
                await ServerNetworkManager.shared
                    .clearClientConnectionPolicy(for: AgentProviderKind.claudeMCPClientID, runID: runID)
            }
        }

        /// Clears `processIDs`, or every registered one. Fixture teardown clears those of processes
        /// that were never shut down.
        static func clearProcessIDs(_ processIDs: Set<pid_t>? = nil) async {
            let cleared = processIDs ?? registeredProcessIDs
            registeredProcessIDs.subtract(cleared)
            for processID in cleared {
                await ServerNetworkManager.shared
                    .clearExpectedAgentPID(processID, for: AgentProviderKind.claudeMCPClientID)
            }
        }

        /// Records a session start and returns the error it must fail with, if any.
        fileprivate func recordSessionStart(
            runtime: Int,
            resuming existingSessionID: String?
        ) -> NativeAgentRuntimeControllerError? {
            sessionStarts += 1
            sessionStartTargets.append(existingSessionID)
            guard failingStarts.isEmpty else { return failingStarts.removeFirst() }
            events.append(.sessionStarted(runtime: runtime))
            return nil
        }

        /// Makes the real controller's checks and records the write in one step, as the controller
        /// does without suspending. A cancelled caller, an exited process, or a `.duringReply`
        /// delivery that `steeringSupport` doesn't allow throws, and nothing is recorded.
        fileprivate func recordSentMessage(
            _ text: String,
            delivery: NativeAgentRuntimeMessageDelivery,
            turnID: UUID,
            runtime: Int,
            processExited: Bool
        ) throws {
            if Task.isCancelled {
                throw NativeAgentRuntimeControllerError.cancelledBeforeWrite
            }
            if processExited {
                throw NativeAgentRuntimeControllerError.processNotRunning
            }
            if delivery == .duringReply, steeringSupport != .duringReply {
                throw NativeAgentRuntimeControllerError.steeringDuringReplyUnsupported
            }
            sentMessages.append(text)
            sentDeliveries.append(delivery)
            sentTurnIDs.append(turnID)
            events.append(.messageSent(runtime: runtime))
        }

        fileprivate func beginSend() -> (hold: StartupTestHeldGate?, failure: NativeAgentRuntimeControllerError?) {
            (sendHold, failingSends.isEmpty ? nil : failingSends.removeFirst())
        }

        fileprivate func takeEventsDuringSend() -> [NativeAgentRuntimeEvent] {
            defer { eventsDuringNextSend = [] }
            return eventsDuringNextSend
        }

        fileprivate func recordControl(_ control: Control) {
            controls.append(control)
        }

        fileprivate func recordReconcile() throws {
            reconcileSentMessageCounts.append(sentMessages.count)
            if !failingReconciles.isEmpty {
                throw failingReconciles.removeFirst()
            }
        }

        fileprivate func recordEventStreamReopened() {
            eventStreamsReopened += 1
        }

        fileprivate func answerSteeringSupport() async -> NativeAgentRuntimeSteeringSupport {
            if let steeringSupportHold {
                await steeringSupportHold.wait()
            }
            return steeringSupport
        }

        fileprivate func answerTurnInFlight(runtime: Int) async -> Bool {
            if let turnInFlightHold {
                await turnInFlightHold.wait()
            }
            return runtimesWithTurnInFlight.contains(runtime)
        }

        fileprivate func awaitEventSetup(runtime: Int) async {
            await eventSetupHolds[runtime]?.wait()
        }

        fileprivate func answerIdleProbe() async -> NativeAgentRuntimeIdleProbe {
            if let probeHold {
                await probeHold.wait()
            }
            return NativeAgentRuntimeIdleProbe(
                turnInFlight: probeReportsTurnInFlight,
                hasLiveBackgroundTasks: probeReportsLiveBackgroundTasks
            )
        }

        fileprivate func beginShutdown() -> StartupTestHeldGate? {
            shutdownsStarted += 1
            return shutdownHold
        }

        fileprivate func finishShutdown(_ observation: ShutdownObservation) async {
            await Self.clearProcessIDs([processIDs[observation.runtime]])
            shutdownObservations.append(observation)
            events.append(.shutdownFinished(runtime: observation.runtime))
        }
    }

    /// Claude-compatible runtime that reports to its recorder and emits only the events a test
    /// sends it, so a run it receives stays running until the test ends it or cancels it.
    actor StartupTestClaudeRuntime: NativeAgentRuntimeControlling {
        private let recorder: StartupTestClaudeRecorder
        private let index: Int
        private var sessionStarted = false
        private var startedSessionID: String?
        private var eventStream: AsyncStream<NativeAgentRuntimeEvent>
        private var eventContinuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
        private var eventStreamGeneration: UInt64 = 1
        private var eventStreamFinished = false
        private var processExited = false

        init(recorder: StartupTestClaudeRecorder, index: Int) {
            self.recorder = recorder
            self.index = index
            (eventStream, eventContinuation) = AsyncStream.makeStream()
        }

        var hasActiveSession: Bool {
            sessionStarted
        }

        var hasTurnInFlight: Bool {
            get async { await recorder.answerTurnInFlight(runtime: index) }
        }

        /// `.unavailable` once the process has exited, as the real controller reports it.
        var steeringSupport: NativeAgentRuntimeSteeringSupport {
            get async { processExited ? .unavailable : await recorder.answerSteeringSupport() }
        }

        var events: AsyncStream<NativeAgentRuntimeEvent> {
            eventStream
        }

        var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) {
            (eventStreamGeneration, eventStream)
        }

        /// Opens a new stream only when the last one has finished, as the real controller does.
        func ensureEventsStreamReady() async {
            await recorder.awaitEventSetup(runtime: index)
            guard eventStreamFinished else { return }
            await replaceEventStream()
        }

        func resetEventsStreamForNewRun() async {
            eventContinuation.finish()
            await replaceEventStream()
        }

        private func replaceEventStream() async {
            eventStreamGeneration &+= 1
            eventStreamFinished = false
            (eventStream, eventContinuation) = AsyncStream.makeStream()
            await recorder.recordEventStreamReopened()
        }

        func startOrResume(
            existingSessionID: String?,
            model _: String?,
            effortLevel _: NativeAgentRuntimeEffortLevel?,
            systemPromptOverride _: String?
        ) async throws -> NativeAgentRuntimeSessionRef {
            if !sessionStarted || processExited {
                await recorder.recordProcessStart(runtime: index)
            }
            if let failure = await recorder.recordSessionStart(runtime: index, resuming: existingSessionID) {
                throw failure
            }
            sessionStarted = true
            processExited = false
            let sessionID = existingSessionID ?? "startup-test-claude"
            startedSessionID = sessionID
            return NativeAgentRuntimeSessionRef(sessionID: sessionID)
        }

        /// The session this runtime was started with, as a live process reports it.
        func currentSessionRef() -> NativeAgentRuntimeSessionRef {
            NativeAgentRuntimeSessionRef(sessionID: startedSessionID ?? "startup-test-claude")
        }

        func applyModelAndEffort(model: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
            await recorder.recordAppliedModel(model, runtime: index)
        }

        func reconcileModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> Bool {
            try await recorder.recordReconcile()
            return true
        }

        /// Registers the input after the write and announces it, as the real controller does.
        func sendUserMessage(_ text: String, delivery: NativeAgentRuntimeMessageDelivery) async throws -> UUID {
            let send = await recorder.beginSend()
            if let hold = send.hold {
                await hold.wait()
            }
            if let failure = send.failure {
                throw failure
            }
            let turnID = UUID()
            try await recorder.recordSentMessage(
                text,
                delivery: delivery,
                turnID: turnID,
                runtime: index,
                processExited: processExited
            )
            for event in await recorder.takeEventsDuringSend() {
                eventContinuation.yield(event)
            }
            eventContinuation.yield(.inputRegistered(turnID: turnID))
            return turnID
        }

        func emit(_ event: NativeAgentRuntimeEvent) {
            eventContinuation.yield(event)
        }

        /// The process exits while its event stream stays open, as a real process's does until its
        /// output closes. Later sends fail without a write.
        func exitKeepingEventStreamOpen() {
            processExited = true
        }

        /// Ends the event stream as the process exiting does. Later sends fail without a write.
        func finishEventStream() {
            exitKeepingEventStreamOpen()
            eventStreamFinished = true
            eventContinuation.finish()
        }

        func interruptTurn(reason _: String) async -> NativeAgentRuntimeInterruptOutcome {
            await recorder.recordControl(.interrupt)
            let outcome = await recorder.interruptOutcome
            if await recorder.exitsWhenInterrupted {
                finishEventStream()
            }
            return outcome
        }

        func shutdown() async {
            let cancelledAtStart = Task.isCancelled
            if let hold = await recorder.beginShutdown() {
                await hold.wait()
            }
            sessionStarted = false
            eventStreamFinished = true
            eventContinuation.finish()
            await recorder.finishShutdown(.init(
                runtime: index,
                cancelledAtStart: cancelledAtStart,
                cancelledAtFinish: Task.isCancelled
            ))
        }

        func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) async {
            await recorder.recordControl(.permissionAnswered(requestID: id, decision: decision))
        }

        func idleProbe() async -> NativeAgentRuntimeIdleProbe {
            await recorder.answerIdleProbe()
        }
    }

    /// A clock that moves only when the test advances it. Through `idleClock`, a sleeper wakes when
    /// time reaches its deadline, not when its task is cancelled, so a replaced idle timer can wake
    /// after its successor is installed. Through `cancellableClock`, a sleep ends as soon as its
    /// task is cancelled, as `Task.sleep` does.
    @MainActor
    final class StartupTestManualClock {
        private struct Sleeper {
            let id: UUID
            let deadline: ContinuousClock.Instant
            let continuation: CheckedContinuation<Void, Error>
        }

        private(set) var now = ContinuousClock.now
        private var sleepers: [Sleeper] = []

        /// The deadline of every sleeper, in the order they began sleeping.
        var pendingDeadlines: [ContinuousClock.Instant] {
            sleepers.map(\.deadline)
        }

        var idleClock: AgentProviderIdleClock {
            AgentProviderIdleClock(
                now: { self.now },
                sleepUntil: { deadline in try await self.sleep(until: deadline) }
            )
        }

        var cancellableClock: AgentProviderIdleClock {
            AgentProviderIdleClock(
                now: { self.now },
                sleepUntil: { deadline in try await self.cancellableSleep(until: deadline) }
            )
        }

        func advance(by duration: Duration) {
            now = now + duration
            let due = sleepers.filter { $0.deadline <= now }
            sleepers.removeAll { $0.deadline <= now }
            due.forEach { $0.continuation.resume() }
        }

        /// Resumes every sleeper by throwing a cancellation. Teardown calls it so that no
        /// continuation stays suspended after the test.
        func cancelSleepers() {
            let pending = sleepers
            sleepers.removeAll()
            pending.forEach { $0.continuation.resume(throwing: CancellationError()) }
        }

        private func sleep(until deadline: ContinuousClock.Instant, id: UUID = UUID()) async throws {
            guard deadline > now else { return }
            try await withCheckedThrowingContinuation { continuation in
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
            }
        }

        private func cancellableSleep(until deadline: ContinuousClock.Instant) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await sleep(until: deadline, id: id)
            } onCancel: {
                Task { @MainActor in self.cancelSleeper(id) }
            }
        }

        private func cancelSleeper(_ id: UUID) {
            guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
            sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    /// The idle timers' inputs in a startup test. Claude's timer treats a run ID in
    /// `runIDsWithActiveMCPTools` or `runIDsWithActiveChildWaits` as having that MCP work in flight.
    @MainActor
    final class StartupTestIdleEnvironment {
        let clock = StartupTestManualClock()
        var idleMinutes = GlobalSettingsStore.defaultIdleProviderShutdownMinutes
        var runIDsWithActiveMCPTools: Set<UUID> = []
        var runIDsWithActiveChildWaits: Set<UUID> = []
    }

    /// Waits until `outcomes()` holds `expected.count` idle-timer decisions and checks them.
    /// Decisions of replaced timers are left out unless `countingStale` is set.
    @MainActor
    func startupTestExpectIdleOutcomes(
        _ expected: [AgentProviderIdleTimerOutcome],
        in outcomes: @escaping @MainActor () -> [AgentProviderIdleTimerOutcome],
        countingStale: Bool = false,
        _ label: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        func observed() -> [AgentProviderIdleTimerOutcome] {
            countingStale ? outcomes() : outcomes().filter { $0 != .stale }
        }
        try await startupTestEventually(file: file, line: line) { observed().count >= expected.count }
        XCTAssertEqual(observed(), expected, label, file: file, line: line)
    }

    /// One `agent_run` call in a task of its own, so a test can go on while the call waits.
    @MainActor
    final class StartupTestAgentRunCall {
        private var reply: [String: Value]?
        private var error: Error?
        private(set) var finished = false

        init(
            _ op: String,
            sessionID: UUID,
            message: String? = nil,
            through service: AgentRunMCPToolService
        ) {
            var args: [String: Value] = ["op": .string(op), "session_id": .string(sessionID.uuidString)]
            args["message"] = message.map(Value.string)
            Task { @MainActor [args] in
                do {
                    self.reply = try await service.execute(args: args).objectValue
                } catch {
                    self.error = error
                }
                self.finished = true
            }
        }

        /// The reply. Fails the test and returns nil if the call was refused or doesn't return.
        func value(file: StaticString = #filePath, line: UInt = #line) async -> [String: Value]? {
            guard await startupTestWaitBounded(until: { self.finished }) else {
                XCTFail("The call didn't return", file: file, line: line)
                return nil
            }
            if let error {
                XCTFail("The call was refused: \(error)", file: file, line: line)
            }
            return reply
        }

        /// The text of the refusal. Fails the test and returns an empty text if there was none.
        func refusal(file: StaticString = #filePath, line: UInt = #line) async -> String {
            guard await startupTestWaitBounded(until: { self.finished }), let error else {
                XCTFail("The call wasn't refused: \(String(describing: reply))", file: file, line: line)
                return ""
            }
            return String(describing: error)
        }
    }

    /// Holds every caller of `wait()` until `release()`; later callers pass straight through.
    @MainActor
    final class StartupTestHeldGate {
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var isWaiting: Bool {
            !waiters.isEmpty
        }

        func wait() async {
            guard !released else { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release() {
            released = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    /// Readiness dependency whose selected calls (1-based) suspend until the test releases them,
    /// and whose calls can fail with a typed readiness error. `enter()` is the Boolean enabler
    /// form, `require()` the throwing form; a `false` release surfaces through `require()` as the
    /// catalog-readiness rejection a Boolean enabler adapts to.
    @MainActor
    final class StartupTestGatedReadiness {
        private(set) var callCount = 0
        var onCall: ((Int) -> Void)?
        /// Calls (1-based) that fail immediately with the given error.
        var failures: [Int: Error] = [:]
        private let gatedCalls: Set<Int>
        private var waiters: [Int: CheckedContinuation<Result<Void, Error>, Never>] = [:]

        init(gatedCalls: Set<Int>) {
            self.gatedCalls = gatedCalls
        }

        func enter() async -> Bool {
            if case .success = await nextOutcome() {
                return true
            }
            return false
        }

        func require() async throws {
            try await nextOutcome().get()
        }

        private func nextOutcome() async -> Result<Void, Error> {
            callCount += 1
            let call = callCount
            onCall?(call)
            if let failure = failures[call] {
                return .failure(failure)
            }
            guard gatedCalls.contains(call) else { return .success(()) }
            return await withCheckedContinuation { continuation in
                waiters[call] = continuation
            }
        }

        func isWaiting(_ call: Int) -> Bool {
            waiters[call] != nil
        }

        func release(_ call: Int, ready: Bool) {
            waiters.removeValue(forKey: call)?.resume(returning: Self.outcome(ready: ready))
        }

        func release(_ call: Int, failingWith error: Error) {
            waiters.removeValue(forKey: call)?.resume(returning: .failure(error))
        }

        func releaseAll(ready: Bool) {
            let pending = waiters
            waiters.removeAll()
            for continuation in pending.values {
                continuation.resume(returning: Self.outcome(ready: ready))
            }
        }

        private static func outcome(ready: Bool) -> Result<Void, Error> {
            ready ? .success(()) : .failure(MCPBootstrapReadinessError.catalogReadinessRejected)
        }
    }

    /// Codex controller that records native startup and first-turn dispatch, optionally holding
    /// startup (which stands in for native start plus routing) until the test releases it, or
    /// failing it with `startupError` or with what `startupHook` throws for the start's resume
    /// target; `compactError` fails a compaction request, after `compactHold` releases it when one
    /// is set. `scriptedStarts` answers starts in call order the way the app-server does.
    @MainActor
    final class StartupTestCodexController: @preconcurrency CodexSessionControlling {
        /// How the app-server answers one `startOrResume` call.
        enum ScriptedStart {
            /// The request named `method` times out, as `CodexAppServerClient` reports it.
            case requestTimeout(method: String)
            /// The app-server process isn't running when the start sends its requests.
            case processNotRunning
            /// `thread/resume` fails because Codex cannot find the rollout at `rolloutPath`.
            case missingRollout(rolloutPath: String)
            /// The thread named `threadID` starts or resumes, with `rolloutPath` as its history file.
            case succeed(threadID: String, rolloutPath: String? = nil)
        }

        private(set) var hasActiveThread = false
        private(set) var currentSessionReference: CodexNativeSessionController.SessionRef?
        private(set) var startOrResumeCount = 0
        /// Answers to later starts, used up in order once `startupHook`, the startup gate, and
        /// `startupError` have passed; with none left a start succeeds as `startup-ticket-test`.
        var scriptedStarts: [ScriptedStart] = []
        /// How many times `shutdown()` began.
        private(set) var shutdownCount = 0
        /// How many thread snapshots were read, as the stall watchdog's probe reads them.
        private(set) var snapshotReadCount = 0
        var snapshotLatestTurnStatus: CodexNativeSessionController.TurnStatus?
        /// The turn that `snapshotLatestTurnStatus` belongs to.
        var snapshotLatestTerminalTurnID: String?
        /// The turn that a thread snapshot reports as running; nil reports an idle thread.
        var snapshotActiveTurnID: String?
        /// Reports a running thread without naming the turn, as when the turn ends between the two
        /// requests of one read.
        var snapshotIsActiveWithoutTurnID = false
        /// Answers a full thread read when set. The watchdog's probe keeps its own answer.
        var fullSnapshot: CodexNativeSessionController.ThreadSnapshot?
        /// Holds the answer to each full thread read back, also a failed one, so it can be out of date.
        var snapshotHold: StartupTestHeldGate?
        /// Fails every later thread snapshot.
        var snapshotError: Error?
        /// How many times the test requested thread compaction.
        private(set) var compactCallCount = 0
        /// The resume target of each start, `nil` for a fresh thread.
        private(set) var startOrResumeTargets: [CodexNativeSessionController.SessionRef?] = []
        var startupHook: ((CodexNativeSessionController.SessionRef?) async throws -> Void)?
        private(set) var startUserTurnTexts: [String] = []
        private(set) var steerUserTurnTexts: [String] = []
        /// Rejects every later steer when set, the way the app-server does for a turn it can't steer.
        var steerError: CodexTurnSteerError?
        var steer: ((String, [AgentImageAttachment]) async throws -> String)?
        var prepareMismatch: ((String, String) async -> Bool)?
        /// Holds every later turn-start request open after it was recorded.
        var startUserTurnHold: StartupTestHeldGate?
        /// Fails every later turn-start request, after its hold.
        var startUserTurnError: Error?
        private(set) var failedStartUserTurnCount = 0
        /// Every server-request response, in the order it reached the controller.
        private(set) var serverRequestResponses: [(id: CodexAppServerRequestID, result: [String: Any])] = []
        var startupError: Error?
        var compactError: Error?
        var compactHold: StartupTestHeldGate?
        /// Answers hook discovery when set; otherwise discovery reports an empty inventory.
        var hookList: (() throws -> CodexHookInventory)?
        /// Holds each hook discovery until the test releases it.
        var hookListHold: StartupTestHeldGate?
        /// Answers a hook-trust write with the verified inventory when set; otherwise the write
        /// fails as unsupported, like a controller without hook trust.
        var hookTrust: (([CodexHookTrustCandidate], String) throws -> CodexHookInventory)?
        /// Returns the gate `shutdown()` waits for after it begins, if any.
        var shutdownHold: () -> StartupTestHeldGate? = { nil }
        var onShutdownFinished: () -> Void = {}
        private var gatesStartup: Bool
        private var startupWaiters: [CheckedContinuation<Void, Never>] = []

        init(gatesStartup: Bool) {
            self.gatesStartup = gatesStartup
        }

        var isStartupWaiting: Bool {
            !startupWaiters.isEmpty
        }

        func releaseStartup() {
            gatesStartup = false
            let waiters = startupWaiters
            startupWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        /// The stream the coordinator listens to when set; otherwise each listener gets a stream that
        /// never yields or ends.
        var liveEvents: (
            stream: AsyncStream<CodexNativeSessionController.Event>,
            continuation: AsyncStream<CodexNativeSessionController.Event>.Continuation
        )?
        private var lostTransport = false
        var hasObservedUnexpectedTransportEnd: Bool {
            lostTransport
        }

        /// Every objective that reached the controller. Setting one always fails.
        private(set) var goalObjectives: [String] = []

        /// Does what the real controller does when its process exits: reports the closed transport,
        /// ends `liveEvents`, and refuses every later start. Without `endsEvents`, whoever reads the events
        /// hasn't noticed yet.
        func loseTransport(endsEvents: Bool = true) {
            lostTransport = true
            guard endsEvents else { return }
            liveEvents?.continuation.yield(.error("Codex transport closed unexpectedly."))
            liveEvents?.continuation.finish()
        }

        private(set) var hasListener = false

        var events: AsyncStream<CodexNativeSessionController.Event> {
            hasListener = true
            return liveEvents?.stream ?? AsyncStream { _ in }
        }

        func ensureEventsStreamReady() {}

        func startOrResume(
            existing: CodexNativeSessionController.SessionRef?,
            baseInstructions: String
        ) async throws -> CodexNativeSessionController.SessionRef {
            try await startOrResume(
                existing: existing,
                baseInstructions: baseInstructions,
                model: nil,
                reasoningEffort: nil,
                serviceTier: nil
            )
        }

        func startOrResume(
            existing: CodexNativeSessionController.SessionRef?,
            baseInstructions: String,
            model: String?,
            reasoningEffort: String?
        ) async throws -> CodexNativeSessionController.SessionRef {
            try await startOrResume(
                existing: existing,
                baseInstructions: baseInstructions,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: nil
            )
        }

        func startOrResume(
            existing: CodexNativeSessionController.SessionRef?,
            baseInstructions _: String,
            model: String?,
            reasoningEffort: String?,
            serviceTier _: String?
        ) async throws -> CodexNativeSessionController.SessionRef {
            startOrResumeCount += 1
            startOrResumeTargets.append(existing)
            if lostTransport {
                throw CodexSessionControllerError.invalidLifecycleState("terminated")
            }
            try await startupHook?(existing)
            if gatesStartup {
                await withCheckedContinuation { continuation in
                    startupWaiters.append(continuation)
                }
            }
            if let startupError {
                throw startupError
            }
            var threadID = "startup-ticket-test"
            var rolloutPath: String?
            if !scriptedStarts.isEmpty {
                switch scriptedStarts.removeFirst() {
                case let .requestTimeout(method):
                    throw CodexAppServerClient.ClientError.requestFailed(.init(
                        method: method,
                        code: nil,
                        message: "Request timed out after 120.0s",
                        data: nil
                    ))
                case .processNotRunning:
                    throw CodexAppServerClient.ClientError.processNotRunning
                case let .missingRollout(rolloutPath):
                    throw CodexAppServerClient.ClientError.requestFailed(.init(
                        method: "thread/resume",
                        code: -32600,
                        message: "failed to resolve rollout path \(rolloutPath): file does not exist",
                        data: nil
                    ))
                case let .succeed(scriptedThreadID, scriptedRolloutPath):
                    threadID = scriptedThreadID
                    rolloutPath = scriptedRolloutPath
                }
            }
            let reference = CodexNativeSessionController.SessionRef(
                conversationID: threadID,
                rolloutPath: rolloutPath,
                model: model,
                reasoningEffort: reasoningEffort
            )
            hasActiveThread = true
            currentSessionReference = reference
            return reference
        }

        func readThreadSnapshot(
            includeTurns _: Bool,
            timeout _: TimeInterval?
        ) async throws -> CodexNativeSessionController.ThreadSnapshot {
            let answer = Result {
                let snapshot = try readSnapshot(omittingActiveTurnID: snapshotIsActiveWithoutTurnID)
                return fullSnapshot ?? snapshot
            }
            await snapshotHold?.wait()
            return try answer.get()
        }

        /// Leaves out the ID of a running turn, as the real probe does on a paginated thread.
        func readWatchdogProbeSnapshot(
            timeout _: TimeInterval?
        ) async throws -> CodexNativeSessionController.ThreadSnapshot {
            try readSnapshot(omittingActiveTurnID: true)
        }

        private func readSnapshot(omittingActiveTurnID: Bool) throws -> CodexNativeSessionController.ThreadSnapshot {
            snapshotReadCount += 1
            if let snapshotError {
                throw snapshotError
            }
            let isActive = snapshotActiveTurnID != nil || snapshotIsActiveWithoutTurnID
            let activeTurnID = omittingActiveTurnID ? nil : snapshotActiveTurnID
            return CodexNativeSessionController.ThreadSnapshot(
                conversationID: "startup-ticket-test",
                rolloutPath: nil,
                model: nil,
                reasoningEffort: nil,
                runtimeStatus: isActive ? .active(activeFlags: []) : .idle,
                currentTurnID: activeTurnID,
                activeTurnIDs: activeTurnID.map { [$0] } ?? [],
                latestTerminalTurnID: snapshotLatestTerminalTurnID,
                latestTurnStatus: snapshotLatestTurnStatus
            )
        }

        func setThreadName(_: String, threadID _: String?) async throws {}

        func listHooksForCurrentWorkspace() async throws -> CodexHookInventory {
            await hookListHold?.wait()
            if let hookList {
                return try hookList()
            }
            return try CodexHookInventory(executionCWD: FileManager.default.temporaryDirectory.path, hooks: [])
        }

        func trustHooksForCurrentWorkspace(
            expectedCandidates: [CodexHookTrustCandidate],
            expectedInventoryFingerprint: String
        ) async throws -> CodexHookInventory {
            guard let hookTrust else {
                throw CodexHookTrustError.unsupportedMethod(method: "config/batchWrite")
            }
            return try hookTrust(expectedCandidates, expectedInventoryFingerprint)
        }

        func startUserTurn(
            text: String,
            images _: [AgentImageAttachment],
            model _: String?,
            reasoningEffort _: String?,
            serviceTier _: String?
        ) async throws -> CodexTurnStartReceipt {
            startUserTurnTexts.append(text)
            let submissionID = "startup-ticket-test-\(startUserTurnTexts.count)"
            await startUserTurnHold?.wait()
            if let startUserTurnError {
                failedStartUserTurnCount += 1
                throw startUserTurnError
            }
            return CodexTurnStartReceipt(provisionalSubmissionID: submissionID)
        }

        func steerUserTurn(
            text: String,
            images: [AgentImageAttachment],
            expectedTurnID: String
        ) async throws -> CodexTurnSteerReceipt {
            steerUserTurnTexts.append(text)
            if let steer {
                return try await CodexTurnSteerReceipt(acceptedTurnID: steer(expectedTurnID, images))
            }
            if let steerError {
                throw steerError
            }
            return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
        }

        func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
            expectedCurrentTurnID: String,
            acceptedDispatchTurnID: String
        ) async -> Bool {
            await prepareMismatch?(expectedCurrentTurnID, acceptedDispatchTurnID) ?? true
        }

        func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: expectedTurnID)
        }

        func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
            CodexTurnInterruptReceipt(interruptedTurnID: "startup-ticket-test")
        }

        func compactThread() async throws {
            compactCallCount += 1
            if let compactHold {
                await compactHold.wait()
            }
            if let compactError {
                throw compactError
            }
        }

        func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal? {
            nil
        }

        func setThreadGoalObjective(_ objective: String) async throws -> CodexNativeSessionController.ThreadGoal {
            goalObjectives.append(objective)
            throw CancellationError()
        }

        func setThreadGoalStatus(
            _: CodexNativeSessionController.ThreadGoalStatus
        ) async throws -> CodexNativeSessionController.ThreadGoal {
            throw CancellationError()
        }

        func clearThreadGoal() async throws -> Bool {
            false
        }

        func pendingTurnFailure(
            turnID _: String?
        ) async -> CodexNativeSessionController.TurnFailure? {
            nil
        }

        func acknowledgePendingTurnFailure(
            turnID _: String?,
            failure _: CodexNativeSessionController.TurnFailure
        ) async {}

        func cancelCurrentTurn() async {}

        func shutdown() async {
            shutdownCount += 1
            if let hold = shutdownHold() {
                await hold.wait()
            }
            onShutdownFinished()
        }

        func respondToServerRequest(id: CodexAppServerRequestID, result: [String: Any]) async {
            serverRequestResponses.append((id, result))
        }
    }
#endif
