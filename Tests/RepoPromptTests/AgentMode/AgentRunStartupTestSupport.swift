import Foundation
@testable import RepoPromptApp
import XCTest

#if DEBUG
    /// Polls `condition` until it holds or `seconds` elapse and reports whether it held. Every
    /// bounded wait in the startup suites goes through here, so a start that never settles fails
    /// the test instead of hanging the suite. The deadline is monotonic so a wall-clock change can't
    /// stretch or cut it, and a cancelled caller stops polling instead of spinning until the deadline.
    @MainActor
    func startupTestWaitBounded(seconds: TimeInterval = 5, until condition: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        while clock.now < deadline, !Task.isCancelled {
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

    /// Runs `operation` as a labelled test step bounded by `seconds` and returns its result.
    ///
    /// An error the operation throws comes back whole inside `StartupTestStepError`, so the caller
    /// still sees the producer's own failure rather than a timeout or a cancellation. When the
    /// operation doesn't finish in time, the step records one failure naming `step` at the caller,
    /// cancels the operation, and throws `StartupTestStepTimeout`. The wait never awaits the
    /// operation itself, so an operation that ignores cancellation is left running, not joined.
    @MainActor
    func startupTestAwaitResult<T>(
        _ step: String,
        seconds: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await startupTestAwaitResult(
            step,
            seconds: seconds,
            alsoCancelling: nil,
            file: file,
            line: line,
            operation
        )
    }

    /// Joins `task` as a labelled step bounded by `seconds`, returning its value or throwing its own
    /// error inside `StartupTestStepError`. A timed-out join also cancels `task`.
    @MainActor
    func startupTestTaskResult<T>(
        _ task: Task<T, some Error>,
        _ step: String,
        seconds: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> T {
        try await startupTestAwaitResult(
            step,
            seconds: seconds,
            alsoCancelling: { task.cancel() },
            file: file,
            line: line
        ) {
            try await task.value
        }
    }

    /// Joins every task in `tasks`, in order, against one shared deadline, so a collection doesn't
    /// get `seconds` per task. The first task error comes back inside `StartupTestStepError`; a
    /// timed-out join cancels every task.
    @MainActor
    func startupTestTaskResults<T>(
        _ tasks: [Task<T, some Error>],
        _ step: String,
        seconds: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [T] {
        try await startupTestAwaitResult(
            step,
            seconds: seconds,
            alsoCancelling: { tasks.forEach { $0.cancel() } },
            file: file,
            line: line
        ) {
            var values: [T] = []
            for task in tasks {
                try await values.append(task.value)
            }
            return values
        }
    }

    @MainActor
    private func startupTestAwaitResult<T>(
        _ step: String,
        seconds: TimeInterval,
        alsoCancelling cancelJoined: (() -> Void)?,
        file: StaticString,
        line: UInt,
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        var outcome: Result<T, Error>?
        let finished = startupTestRunTracked({
            do {
                outcome = try await .success(operation())
            } catch {
                outcome = .failure(error)
            }
        }, in: nil, alsoCancelling: cancelJoined)
        let didFinish = await startupTestWaitBounded(seconds: seconds) { finished.value }
        guard didFinish, let outcome else {
            finished.cancel()
            // A caller cancelled while waiting stops early and gets its own CancellationError, with no
            // timeout failure recorded.
            try Task.checkCancellation()
            XCTFail("Timed out after \(seconds) s: \(step)", file: file, line: line)
            throw StartupTestStepTimeout(step: step, seconds: seconds)
        }
        return try outcome.mapError { StartupTestStepError(step: step, underlying: $0) }.get()
    }

    /// A bounded step that didn't finish in time. The failure is already recorded at the caller.
    struct StartupTestStepTimeout: Error, CustomStringConvertible {
        let step: String
        let seconds: TimeInterval

        var description: String {
            "Timed out after \(seconds) s: \(step)"
        }
    }

    /// The error a labelled step's own operation threw, kept whole in `underlying` so a caller can
    /// still match the producer's failure.
    struct StartupTestStepError: Error, CustomStringConvertible, LocalizedError {
        let step: String
        let underlying: any Error

        var description: String {
            "\(step) failed: \(underlying)"
        }

        var errorDescription: String? {
            "\(step) failed: \(underlying.localizedDescription)"
        }
    }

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
        acpProvider: (any ACPAgentProvider)? = nil
    ) -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: storageRoot.path,
            testWorkspaceDirectory: storageRoot,
            codexControllerFactory: { runID, _, _, _, _, _ in
                codexControllers.map { recorder in MainActor.assumeIsolated { recorder.makeController(runID: runID) } }
                    ?? controller
            },
            claudeControllerFactory: claude.map { recorder in
                { runID, _, _, _ in MainActor.assumeIsolated { recorder.makeRuntime(runID: runID) } }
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
            }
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

        /// Completes the active native turn as the app-server reports it: started, then completed.
        func completeActiveTurn(turnID: String) async throws {
            let coordinator = viewModel.test_codexCoordinator
            await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: turnID), session: session, sourceController: controller)
            await coordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: turnID, status: .completed),
                session: session,
                sourceController: controller
            )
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

        private(set) var runtimes: [StartupTestClaudeRuntime] = []
        /// The process run ID each runtime was created for, in creation order.
        private(set) var runtimeRunIDs: [UUID] = []
        /// Session starts, counting the ones `failingStarts` failed.
        private(set) var sessionStarts = 0
        /// The resume target of each session start, `nil` for a fresh start.
        private(set) var sessionStartTargets: [String?] = []
        /// Errors the next session starts throw, one per start in order, after the start is recorded.
        var failingStarts: [NativeAgentRuntimeControllerError] = []
        private(set) var sentMessages: [String] = []
        /// The provider turn each sent message started, in send order.
        private(set) var sentTurnIDs: [UUID] = []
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
        /// What `hasTurnInFlight` reports, read once `turnInFlightHold` is released.
        var reportsTurnInFlight = false
        /// When set, `hasTurnInFlight` waits for it before answering.
        var turnInFlightHold: StartupTestHeldGate?
        private(set) var controls: [Control] = []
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

        func makeRuntime(runID: UUID) -> StartupTestClaudeRuntime {
            let index = runtimes.count
            let runtime = StartupTestClaudeRuntime(recorder: self, index: index)
            runtimes.append(runtime)
            runtimeRunIDs.append(runID)
            events.append(.created(runtime: index))
            return runtime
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

        fileprivate func recordSentMessage(_ text: String, turnID: UUID, runtime: Int) {
            sentMessages.append(text)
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

        fileprivate func answerTurnInFlight() async -> Bool {
            if let turnInFlightHold {
                await turnInFlightHold.wait()
            }
            return reportsTurnInFlight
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

        fileprivate func finishShutdown(_ observation: ShutdownObservation) {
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

        init(recorder: StartupTestClaudeRecorder, index: Int) {
            self.recorder = recorder
            self.index = index
            (eventStream, eventContinuation) = AsyncStream.makeStream()
        }

        var hasActiveSession: Bool {
            sessionStarted
        }

        var hasTurnInFlight: Bool {
            get async { await recorder.answerTurnInFlight() }
        }

        var events: AsyncStream<NativeAgentRuntimeEvent> {
            eventStream
        }

        var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<NativeAgentRuntimeEvent>) {
            (eventStreamGeneration, eventStream)
        }

        func ensureEventsStreamReady() {}

        func resetEventsStreamForNewRun() {
            eventContinuation.finish()
            eventStreamGeneration &+= 1
            (eventStream, eventContinuation) = AsyncStream.makeStream()
        }

        func startOrResume(
            existingSessionID: String?,
            model _: String?,
            effortLevel _: NativeAgentRuntimeEffortLevel?,
            systemPromptOverride _: String?
        ) async throws -> NativeAgentRuntimeSessionRef {
            if let failure = await recorder.recordSessionStart(runtime: index, resuming: existingSessionID) {
                throw failure
            }
            sessionStarted = true
            let sessionID = existingSessionID ?? "startup-test-claude"
            startedSessionID = sessionID
            return NativeAgentRuntimeSessionRef(sessionID: sessionID)
        }

        /// The session this runtime was started with, as a live process reports it.
        func currentSessionRef() -> NativeAgentRuntimeSessionRef {
            NativeAgentRuntimeSessionRef(sessionID: startedSessionID ?? "startup-test-claude")
        }

        func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {}

        func reconcileModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> Bool {
            try await recorder.recordReconcile()
            return true
        }

        /// Registers the input after the write and announces it, as the real controller does.
        func sendUserMessage(_ text: String) async throws -> UUID {
            let send = await recorder.beginSend()
            if let hold = send.hold {
                await hold.wait()
            }
            if let failure = send.failure {
                throw failure
            }
            let turnID = UUID()
            await recorder.recordSentMessage(text, turnID: turnID, runtime: index)
            for event in await recorder.takeEventsDuringSend() {
                eventContinuation.yield(event)
            }
            eventContinuation.yield(.inputRegistered(turnID: turnID))
            return turnID
        }

        func emit(_ event: NativeAgentRuntimeEvent) {
            eventContinuation.yield(event)
        }

        /// Ends the event stream as the process exiting does.
        func finishEventStream() {
            eventContinuation.finish()
        }

        func interruptTurn(reason _: String) async -> NativeAgentRuntimeInterruptOutcome {
            await recorder.recordControl(.interrupt)
            return .noTurnInFlight
        }

        func shutdown() async {
            let cancelledAtStart = Task.isCancelled
            if let hold = await recorder.beginShutdown() {
                await hold.wait()
            }
            sessionStarted = false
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
        /// Holds each thread snapshot back after it was taken, so its answer can be out of date.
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

        /// Does what the real controller does when its process exits: reports the closed transport,
        /// ends `liveEvents`, and refuses every later start.
        func loseTransport() {
            lostTransport = true
            liveEvents?.continuation.yield(.error("Codex transport closed unexpectedly."))
            liveEvents?.continuation.finish()
        }

        var events: AsyncStream<CodexNativeSessionController.Event> {
            liveEvents?.stream ?? AsyncStream { _ in }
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
            let snapshot = try readSnapshot(omittingActiveTurnID: snapshotIsActiveWithoutTurnID)
            await snapshotHold?.wait()
            return snapshot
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
            images _: [AgentImageAttachment],
            expectedTurnID: String
        ) async throws -> CodexTurnSteerReceipt {
            steerUserTurnTexts.append(text)
            if let steerError {
                throw steerError
            }
            return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
        }

        func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
            expectedCurrentTurnID _: String,
            acceptedDispatchTurnID _: String
        ) async -> Bool {
            true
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

        func setThreadGoalObjective(_: String) async throws -> CodexNativeSessionController.ThreadGoal {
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
