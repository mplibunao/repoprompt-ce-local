import Foundation
import MCP
import OSLog

@MainActor
final class ClaudeAgentModeCoordinator {
    /// A host start couldn't take the session's Claude event inbox because another attempt holds it.
    static let eventsUnavailableMessage = "No message was sent because another Claude run in this session is still active. Send it again when that run finishes."
    static let unexpectedStreamEndMessage = "Claude events stream ended unexpectedly. The run may need to be restarted."
    /// Shown when Claude Code started a turn by itself and no run could take it.
    static let providerTurnRefusedMessage = "RepoPrompt stopped a turn that Claude Code started by itself, such as checking a background command's result, because it couldn't show that turn in this session. Send a message to continue."

    static func mcpInitializationFailureMessage(sessionID: String?) -> String {
        "RepoPrompt MCP failed to initialize for Claude (session \(sessionID ?? "unknown"))."
    }

    typealias ClaudeControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ launchSettings: ControllerLaunchSettings
    ) -> any NativeAgentRuntimeControlling

    /// Closure that waits until the given runID has zero active MCP tool executions.
    /// Throws `CancellationError` if the calling Task is cancelled.
    typealias MCPToolIdleWaiter = (_ runID: UUID) async throws -> Void
    typealias MCPToolEndedCountProvider = (_ runID: UUID) -> Int
    typealias MCPActiveToolQuery = (_ runID: UUID) -> Bool
    typealias ActiveAgentRunWaitQuery = (_ runID: UUID) -> Bool

    enum NativeSessionIntent: Equatable {
        case runAttempt(ownership: AgentRunOwnership, runID: UUID)
        case reconnect(
            runID: UUID,
            providerSessionID: String,
            currency: AgentModeViewModel.PersistentBindingTransitionToken
        )

        var runID: UUID {
            switch self {
            case let .runAttempt(_, runID), let .reconnect(runID, _, _):
                runID
            }
        }

        var allowsFreshStartRecovery: Bool {
            if case .runAttempt = self {
                return true
            }
            return false
        }

        @MainActor
        func isCurrent(for session: AgentTabSession) -> Bool {
            switch self {
            case let .runAttempt(ownership, runID):
                session.isCurrentRunAttemptForCurrentBinding(
                    ownership,
                    expectedRunID: runID
                )
            case let .reconnect(runID, providerSessionID, currency):
                session.persistentBindingTransitionToken() == currency
                    && session.activeRunOwnership == nil
                    && session.runID == runID
                    && session.providerSessionID == providerSessionID
            }
        }
    }

    enum EnsureSessionOutcome: Equatable {
        case ready
        case failed(message: String)
        case superseded
    }

    enum NativeSendOutcome: Equatable {
        case sent
        case failed(message: String)
        /// The process a steer was meant for stopped or changed, and nothing was written.
        case targetLost
        case superseded
    }

    /// What a steer waiting to be sent can do now.
    enum SteerReadiness: Equatable {
        /// The process hasn't said how it takes a steer and is still working.
        case wait
        /// No usable process is left, so the steer can't be sent.
        case refused
        /// The launch settings changed, so sending the steer means replacing the process, and that
        /// process hasn't answered or rejected an earlier steer yet. Replacing it could lose the
        /// earlier steer without a trace.
        case blockedByEarlierSteer
        case ready(SteerDelivery)
    }

    /// How a steer is sent.
    enum SteerDelivery: Equatable {
        /// Into the running reply of the process it was chosen for.
        case duringReply(DirectSteerTarget)
        /// By interrupting the running turn, or by restarting a live process whose launch settings
        /// had changed.
        case interrupting
    }

    /// The process and event stream a steer written during a reply was chosen for.
    struct DirectSteerTarget: Equatable {
        fileprivate let controllerID: ObjectIdentifier
        fileprivate let installation: UUID
    }

    /// The error row for a steer that wasn't sent because its process stopped or changed.
    static let steerTargetLostMessage = "Your message wasn't sent because the Claude Code process it was meant for stopped or changed. It's back in the message box."

    /// The error row for a steer that wasn't sent because an earlier one is unanswered and the
    /// process would have to be replaced for changed settings.
    static let steerBlockedByEarlierSteerMessage = "Your message wasn't sent because the permission or launch settings changed while Claude Code still works on an earlier message. It's back in the message box. Send it again once Claude Code has answered."

    struct HostCapabilities {
        let isSessionCurrent: @MainActor (_ session: AgentTabSession) -> Bool
        let requestUIRefresh: @MainActor (_ session: AgentTabSession, _ urgent: Bool) -> Void
        let scheduleSave: @MainActor (_ session: AgentTabSession) -> Void
        let stageClaudeResumeRecoveryHandoff: @MainActor (_ session: AgentTabSession) async -> Void
        let prependPendingHandoff: @MainActor (_ text: String, _ session: AgentTabSession) -> String
        let didSendHandoff: @MainActor (_ session: AgentTabSession) -> Void
        /// Handles a turn Claude Code started by itself. Returns true when an attempt adopted it,
        /// another start will take it, or the work stopped without adoption. Returns false when no
        /// run can own it and the coordinator must stop that work.
        var adoptProviderTurn: @MainActor (
            _ session: AgentTabSession,
            _ listener: ClaudeControllerEventListener,
            _ turnID: UUID
        ) async -> Bool = { _, _, _ in false }
        /// Cleans up the MCP routing of a provider process run that was stopped or failed.
        var cleanupProviderRun: @MainActor (_ session: AgentTabSession, _ runID: UUID) async -> Void = { _, _ in }

        static var noOp: Self {
            Self(
                isSessionCurrent: { _ in true },
                requestUIRefresh: { _, _ in },
                scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in },
                prependPendingHandoff: { text, _ in text },
                didSendHandoff: { _ in }
            )
        }
    }

    private enum SteeringInterruptSafePointResult {
        case ready
        case cancelled
        case timedOut(
            snapshot: ClaudeAgentToolTrackingHandler.ExplicitProviderToolResultAckSnapshot,
            localCount: Int,
            stillActive: Bool
        )
    }

    private enum ControllerLifecycleError: Error {
        case superseded
    }

    struct DetachedClaudeController {
        fileprivate let binding: AgentPersistentSessionBindingIdentity?
        fileprivate let controller: any NativeAgentRuntimeControlling
        fileprivate let toolHandler: ClaudeAgentToolTrackingHandler?
        /// Permission requests the process raised that nobody answered. Cleanup denies them before
        /// it interrupts or shuts the process down.
        fileprivate var pendingPermissionIDs: [String] = []
    }

    struct ControllerLaunchSettings: Equatable {
        let runtimeVariant: ClaudeCodeRuntimeVariant
        let workspacePath: String?
        let permissionMode: String?
        let allowNativeBashTool: Bool?
        let mcpStrictMode: Bool?
    }

    /// The clock the idle timer reads and sleeps on. A deadline that passes while the Mac sleeps
    /// fires on wake.
    typealias IdleClock = AgentProviderIdleClock

    private typealias IdleTimerArm = AgentProviderIdleTimerArm
    typealias IdleTimerOutcome = AgentProviderIdleTimerOutcome

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeSteering")
    private static let flagSettingsLogger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeFlagSettings")
    private static let idleLogger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeIdleShutdown")
    /// How long a background task the CLI reports live can keep an idle process, counted from the
    /// idle timer's anchor. Past it the process is shut down anyway.
    private static let backgroundTaskKeepAliveCap: Duration = .seconds(120 * 60)
    /// Shown when a resume and its retry both failed and the session started a new conversation.
    /// It doesn't say the transcript handoff arrived: the handoff goes with the message being sent
    /// and stays staged if that send fails.
    static let resumeFallbackNotice = "Claude couldn't resume the previous conversation and started a new one. The new conversation doesn't have this transcript's full history or tool output."

    private weak var providerBindingService: AgentModeProviderBindingService?
    private var hostCapabilities: HostCapabilities = .noOp
    /// Each tab's reader of its Claude process events. It outlives run attempts.
    private var controllerListeners: [UUID: ClaudeControllerEventListener] = [:]
    /// Tabs whose attached controller's stream was read by a listener that was replaced. Cancelling
    /// that reader ended the stream, so the next installation resets the controller's stream first.
    private var abandonedStreamTabIDs: Set<UUID> = []
    /// Retirements of provider work Stop withdrew before any attempt owned it, kept until they
    /// finish, so a later Stop that waits for teardown also waits for one an earlier Stop began.
    private var withdrawnProviderRetirementsByTabID: [UUID: [UUID: Task<Void, Never>]] = [:]
    private let windowID: Int
    private let workspacePathProvider: (AgentTabSession) throws -> String?
    private let claudeControllerFactory: ClaudeControllerFactory
    private let awaitNoActiveMCPTools: MCPToolIdleWaiter?
    private let toolEndedCount: MCPToolEndedCountProvider
    private let hasActiveMCPTools: MCPActiveToolQuery
    private let hasActiveChildAgentRunWaits: ActiveAgentRunWaitQuery
    private let steeringInterruptSafePointTimeoutSeconds: TimeInterval
    private let idleProviderShutdownMinutes: () -> Int
    private let idleClock: IdleClock
    private let idleTimers = PerKeyTaskStore<UUID>()

    /// Per-tab tool tracking handler for Claude sessions.
    /// Each tab gets its own handler instance to isolate correlation state across concurrent sessions.
    private var toolHandlerByTabID: [UUID: ClaudeAgentToolTrackingHandler] = [:]
    private var controllerLaunchSettingsByTabID: [UUID: ControllerLaunchSettings] = [:]
    private var controllerRetirementGenerationByTabID: [UUID: UUID] = [:]
    private var pendingResumeTransferTasksByTabID: [UUID: Task<NativeAgentRuntimeSessionRef, Never>] = [:]
    private var pendingResumeTransferGenerationByTabID: [UUID: UUID] = [:]
    private var retiredResumeTransferTasksByTabID: [UUID: [Task<NativeAgentRuntimeSessionRef, Never>]] = [:]
    #if DEBUG
        /// Called with each idle-timer deadline's decision. Tests wait on it instead of on time.
        var test_idleTimerOutcomeObserver: (@MainActor (_ tabID: UUID, _ outcome: IdleTimerOutcome) -> Void)?
        /// Called when a run attempt is about to wait for the tab's resume transfer.
        var test_runAttemptWillAwaitResumeTransfer: (@MainActor (_ session: AgentTabSession) -> Void)?
        var test_runRouteIsCommitted: (@MainActor (_ runID: UUID, _ tabID: UUID) -> Bool)?
    #endif
    var toolTrackingHooks: AgentToolTrackingHooks = .noOp {
        didSet {
            for handler in toolHandlerByTabID.values {
                handler.hooks = toolTrackingHooks
            }
        }
    }

    init(
        windowID: Int,
        workspacePathProvider: @escaping (AgentTabSession) throws -> String?,
        idleProviderShutdownMinutes: @escaping () -> Int,
        idleClock: IdleClock = .continuous,
        claudeControllerFactory: ClaudeControllerFactory? = nil,
        awaitNoActiveMCPTools: MCPToolIdleWaiter? = nil,
        toolEndedCount: @escaping MCPToolEndedCountProvider = { _ in 0 },
        hasActiveMCPTools: @escaping MCPActiveToolQuery = { _ in false },
        hasActiveChildAgentRunWaits: @escaping ActiveAgentRunWaitQuery = { _ in false },
        steeringInterruptSafePointTimeoutSeconds: TimeInterval = 2.0
    ) {
        self.windowID = windowID
        self.workspacePathProvider = workspacePathProvider
        self.claudeControllerFactory = claudeControllerFactory ?? Self.makeDefaultController
        self.awaitNoActiveMCPTools = awaitNoActiveMCPTools
        self.toolEndedCount = toolEndedCount
        self.hasActiveMCPTools = hasActiveMCPTools
        self.hasActiveChildAgentRunWaits = hasActiveChildAgentRunWaits
        self.steeringInterruptSafePointTimeoutSeconds = steeringInterruptSafePointTimeoutSeconds
        self.idleProviderShutdownMinutes = idleProviderShutdownMinutes
        self.idleClock = idleClock
    }

    private static func makeDefaultController(
        runID: UUID,
        tabID: UUID,
        windowID: Int,
        launchSettings: ControllerLaunchSettings
    ) -> any NativeAgentRuntimeControlling {
        let coreConfig = ClaudeCodeAgentConfig.agentMode(
            runtimeVariant: launchSettings.runtimeVariant,
            permissionMode: launchSettings.permissionMode,
            allowNativeBashTool: launchSettings.allowNativeBashTool,
            mcpStrictMode: launchSettings.mcpStrictMode
        )
        let runtimeConfig = ClaudeCompatiblePluginBridge.runtimeConfig(from: coreConfig, mode: .agentMode)
        return ClaudeCompatibleNativeSessionAdapter(runtimeConfig: runtimeConfig) {
            ClaudeNativeProcessSessionController(
                runID: runID,
                tabID: tabID,
                windowID: windowID,
                workspacePath: launchSettings.workspacePath,
                config: coreConfig,
                // The composer's rule on the standard defaults, which the provider binding service
                // reads too, so the controller and the composer pick the same effort.
                effortChoice: { modelRaw in
                    ClaudeAgentToolPreferences.effortLevel(
                        forModelRaw: modelRaw,
                        agentKind: launchSettings.runtimeVariant.agentKind
                    )
                }
            )
        }
    }

    @discardableResult
    private func updateProviderSessionIDIfNeeded(
        _ candidate: String?,
        for session: AgentTabSession,
        scheduleSave: Bool = true
    ) -> Bool {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty,
              session.providerSessionID != candidate
        else {
            return false
        }
        session.providerSessionID = candidate
        session.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue,
            explicit: nil,
            providerSessionID: candidate,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        guard scheduleSave else { return true }
        session.isDirty = true
        hostCapabilities.scheduleSave(session)
        return true
    }

    func installHostCapabilities(
        _ hostCapabilities: HostCapabilities,
        providerBindingService: AgentModeProviderBindingService
    ) {
        self.hostCapabilities = hostCapabilities
        self.providerBindingService = providerBindingService
    }

    /// Runs when a window's Agent Mode UI is hidden, which doesn't end any session. Resume transfers
    /// and idle timers keep running: a transfer shuts down a process already detached from its
    /// session, and the next message waits for it. Tab-terminal paths await or retire transfers
    /// themselves.
    func stop() {
        controllerLaunchSettingsByTabID.removeAll()
        controllerRetirementGenerationByTabID.removeAll()
    }

    /// Detaches every tab-scoped Claude tool tracker from the coordinator map without blocking.
    ///
    /// Call from workspace-switch discard before the foreground session map is cleared so
    /// recycled tab IDs do not inherit stale tracking state. Do not call from `stop()`, which
    /// also runs when agent mode UI is hidden while sessions remain alive.
    func detachAllClaudeToolTrackingHandlersForWorkspaceSwitch() {
        let handlers = toolHandlerByTabID
        toolHandlerByTabID.removeAll()
        for (tabID, handler) in handlers {
            let session = AgentTabSession(tabID: tabID)
            Task { await handler.stopTracking(for: session) }
        }
    }

    // MARK: - Event listener

    /// Reserves the session's Claude event inbox for one run attempt. A turn Claude Code started by
    /// itself that waits for adoption moves into it. Returns nil while another attempt holds it.
    func reserveEvents(for session: AgentTabSession) -> ClaudeAttemptEventReservation? {
        let listener = eventListener(for: session)
        guard listener.isCurrent(), let subscription = listener.reserve() else { return nil }
        return (listener, subscription)
    }

    /// Work Claude Code started by itself is waiting for adoption, being adopted, or running.
    func hasPendingProviderWork(for session: AgentTabSession) -> Bool {
        guard let listener = controllerListeners[session.tabID] else { return false }
        return listener.isBusy || listener.adoptionTask != nil
    }

    /// Provider work no run attempt owns yet.
    func hasPendingProviderAdoption(for session: AgentTabSession) -> Bool {
        session.activeRunOwnership == nil && hasPendingProviderWork(for: session)
    }

    /// Offers a turn still waiting in the handoff for adoption again, once admission is free. An
    /// adoption that found admission held left the turn to that start, and a start that ended
    /// without reserving the inbox leaves it waiting with no adoption under way.
    private func reofferPendingProviderTurn(for session: AgentTabSession) {
        guard let listener = controllerListeners[session.tabID],
              listener.adoptionTask == nil,
              listener.subscription == nil,
              listener.isCurrent(),
              let turnID = listener.pendingProviderTurnID,
              session.activeRunOwnership == nil,
              session.unresolvedStartupTicket == nil,
              session.mcpPendingStartOwner == nil
        else { return }
        listener.onProviderTurn?(turnID)
    }

    /// Stop while provider work waits for adoption: withdraws it, marks it cancelled, and stops its
    /// process. Returns a join over every withdrawn provider process of this tab still shutting
    /// down, including ones an earlier Stop withdrew, or nil when there is none.
    func cancelPendingProviderAdoption(for session: AgentTabSession) -> (@MainActor () async -> Void)? {
        if hasPendingProviderAdoption(for: session) {
            session.mcpFollowUpRunPending = false
            if !session.terminalCommitInProgress {
                session.runState = .cancelled
            }
            if let retirement = retireProviderController(for: session) {
                retainWithdrawnProviderRetirement(retirement, for: session)
            }
        }
        let retirements = Array((withdrawnProviderRetirementsByTabID[session.tabID] ?? [:]).values)
        guard !retirements.isEmpty else { return nil }
        return {
            for retirement in retirements {
                await retirement.value
            }
        }
    }

    private func retainWithdrawnProviderRetirement(
        _ retirement: (task: Task<NativeAgentRuntimeSessionRef, Never>, generation: UUID?),
        for session: AgentTabSession
    ) {
        let tabID = session.tabID
        let id = UUID()
        withdrawnProviderRetirementsByTabID[tabID, default: [:]][id] = Task { @MainActor [weak self, session] in
            if let generation = retirement.generation {
                // Installs the provider session ID the old process reported, as an idle retirement does.
                await self?.finishPendingClaudeResumeTransfer(retirement.task, generation: generation, for: session)
            } else {
                _ = await retirement.task.value
            }
            guard let self else { return }
            withdrawnProviderRetirementsByTabID[tabID]?.removeValue(forKey: id)
            if withdrawnProviderRetirementsByTabID[tabID]?.isEmpty == true {
                withdrawnProviderRetirementsByTabID.removeValue(forKey: tabID)
            }
        }
    }

    /// A steer ended without its input being accepted. The attempt holding the inbox can settle on
    /// the provider work the steer protected; with `endsAttempt`, it ends instead.
    func notifySteeringSettlement(session: AgentTabSession, protectedIDs: Set<UUID>, endsAttempt: Bool = false) {
        controllerListeners[session.tabID]?.subscription?.append(
            .steeringReleased(protectedIDs: protectedIDs, endsAttempt: endsAttempt)
        )
    }

    /// The steering flush ended, so the attempt holding the inbox checks whether it can settle now.
    func recheckSteeringSettlement(session: AgentTabSession) {
        controllerListeners[session.tabID]?.subscription?.append(.settlementRecheck)
    }

    /// Cleans up the MCP routing of a provider process run whose attempt stopped or failed.
    func cleanupProviderRun(session: AgentTabSession, runID: UUID) async {
        await hostCapabilities.cleanupProviderRun(session, runID)
    }

    /// Records what a runtime init reports, for a run's events and for events no run reads: the
    /// model list, the provider session ID, and the auto-compact window. Every init recomputes the
    /// effective window, including one repeating the last cap: a reset conversation or replaced
    /// process must not keep a stale or missing window. Returns `true` when the window changed, so
    /// the caller can refresh its presentation.
    @discardableResult
    func observeRuntimeInit(_ status: NativeAgentRuntimeRuntimeInitStatus, session: AgentTabSession) -> Bool {
        ClaudeDiscoveredModelStore.current.accept(status.initializeResponse, for: session.selectedAgent)
        updateProviderSessionIDIfNeeded(status.sessionID, for: session)
        session.claudeAutoCompactWindowTokens = status.autoCompactWindowTokens
        guard session.selectedAgent.usesClaudeNativeRuntime else { return false }
        return ClaudeContextUsageEstimator.reconcileContextWindow(session: session, createsUsage: true)
    }

    /// The session's listener, replacing one that is no longer current. A listener is current while
    /// the session, its binding, and its process run are the ones it was created for.
    private func eventListener(for session: AgentTabSession) -> ClaudeControllerEventListener {
        let tabID = session.tabID
        if let listener = controllerListeners[tabID], listener.isCurrent() {
            return listener
        }
        if let stale = controllerListeners.removeValue(forKey: tabID) {
            stale.retire()
            if session.claudeController != nil {
                abandonedStreamTabIDs.insert(tabID)
            }
        }
        // Every binding install mints a new identity, so a rebind makes the listener stale. A
        // transition that ends without one leaves it current, and it routes what it held meanwhile.
        let binding = session.persistentSessionBindingIdentity
        let runID = session.runID
        let listener = ClaudeControllerEventListener { [weak self, weak session] in
            guard let self, let session else { return false }
            return hostCapabilities.isSessionCurrent(session)
                && session.persistentSessionBindingIdentity == binding
                && session.runID == runID
                && !session.bindingTransitionInProgress
        }
        controllerListeners[tabID] = listener
        // Ticket resolution, pending-owner updates, and binding transitions release admission
        // partway through changing the session. The offer runs on the next main-actor turn and
        // checks the session then.
        session.onStartAdmissionReleased = { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                if let listener = controllerListeners[session.tabID] {
                    listener.resumeHeldEvents()
                    if let installation = listener.heldFailureInstallation, listener.isCurrent(),
                       let error = listener.runtimeFailure
                    {
                        listener.heldFailureInstallation = nil
                        deliverIdleFailure(session, listener: listener, installation: installation, error: error)
                    }
                }
                reofferPendingProviderTurn(for: session)
            }
        }
        listener.onBusyChanged = { [weak self, weak session, weak listener] in
            guard let self, let session, let listener else { return }
            // Provider work no attempt owns yet keeps the session pending, as a queued start does.
            if listener.isBusy, session.activeRunOwnership == nil {
                session.mcpFollowUpRunPending = true
            }
            hostCapabilities.requestUIRefresh(session, false)
        }
        listener.onProviderTurn = { [weak self, weak session, weak listener] turnID in
            guard let self, let session, let listener else { return }
            if session.activeRunOwnership == nil {
                session.mcpFollowUpRunPending = true
                hostCapabilities.requestUIRefresh(session, false)
            }
            listener.adoptionTask = Task { [weak self, weak session, weak listener] in
                guard let self, let session, let listener else { return }
                let handled = await hostCapabilities.adoptProviderTurn(session, listener, turnID)
                listener.adoptionTask = nil
                guard !handled, !Task.isCancelled,
                      listener.pendingProviderTurnID == turnID, listener.isCurrent(),
                      controllerListeners[session.tabID] === listener
                else { return }
                // Retiring the exact controller ends the work without authorizing any of its tools.
                retireIdleController(
                    session,
                    listener: listener,
                    error: listener.runtimeFailure ?? Self.providerTurnRefusedMessage
                )
            }
        }
        listener.onIdleEvent = { [weak self, weak session, weak listener] event in
            guard let self, let session, let listener, listener.isCurrent() else { return }
            switch event {
            case let .runtimeInit(status):
                if observeRuntimeInit(status, session: session) {
                    hostCapabilities.requestUIRefresh(session, false)
                }
                if status.isRepoPromptServerFailed {
                    scheduleIdleFailure(
                        session,
                        listener: listener,
                        error: Self.mcpInitializationFailureMessage(sessionID: status.sessionID)
                    )
                }
            case let .error(message):
                scheduleIdleFailure(session, listener: listener, error: message)
            default:
                break
            }
        }
        listener.onStreamEnd = { [weak self, weak session, weak listener] endingInstallation in
            guard let self, let session, let listener, let controller = session.claudeController else { return }
            let handle = await controller.eventStreamHandle
            guard listener.hasInstallation(endingInstallation),
                  controllerListeners[session.tabID] === listener,
                  sessionOwnsClaudeController(controller, for: session)
            else { return }
            // A binding transition that began meanwhile defers the stream end until it is over.
            guard listener.isCurrent() else {
                listener.holdStreamEnd(endingInstallation)
                return
            }
            // The controller already replaced the stream that ended: read the new one.
            if !listener.matches(controller: controller, handle: handle) {
                listener.install(controller: controller, handle: handle)
                return
            }
            if let subscription = listener.subscription {
                subscription.finish()
            } else {
                scheduleIdleFailure(session, listener: listener, error: Self.unexpectedStreamEndMessage)
            }
        }
        return listener
    }

    /// Points the session's listener at `controller`'s current stream. Runs before a new controller
    /// starts and before every send, because a controller replaces its stream after its process exits.
    private func reconcileEventListener(
        for session: AgentTabSession,
        controller: any NativeAgentRuntimeControlling
    ) async {
        _ = eventListener(for: session)
        if abandonedStreamTabIDs.remove(session.tabID) != nil {
            await controller.resetEventsStreamForNewRun()
        } else {
            await controller.ensureEventsStreamReady()
        }
        let handle = await controller.eventStreamHandle
        guard hostCapabilities.isSessionCurrent(session),
              sessionOwnsClaudeController(controller, for: session)
        else { return }
        eventListener(for: session).install(controller: controller, handle: handle)
    }

    /// Reports a process failure that arrived while no attempt reads the inbox, once per
    /// installation. An attempt that took the inbox meanwhile receives it; otherwise the session
    /// shows it and the process is stopped.
    private func scheduleIdleFailure(
        _ session: AgentTabSession,
        listener: ClaudeControllerEventListener,
        error: String
    ) {
        guard listener.runtimeFailure == nil else { return }
        listener.runtimeFailure = error
        deliverIdleFailure(session, listener: listener, installation: listener.installationWitness, error: error)
    }

    /// Reports `installation`'s failure once an adoption under way and the previous run's
    /// publication are done. A binding transition holds it until the listener is current again.
    private func deliverIdleFailure(
        _ session: AgentTabSession,
        listener: ClaudeControllerEventListener,
        installation: UUID,
        error: String
    ) {
        Task { [weak self, weak session, weak listener] in
            guard let self, let session, let listener else { return }
            // An adoption under way reports the failure itself, through its attempt or its refusal.
            await listener.adoptionTask?.value
            // The previous run's terminal state stays as published until its publication is done.
            await listener.awaitTerminalPublication()
            await session.runLifecycle.waitForTerminalCommitCompletion()
            guard listener.hasInstallation(installation),
                  controllerListeners[session.tabID] === listener
            else { return }
            guard listener.isCurrent() else {
                listener.heldFailureInstallation = installation
                return
            }
            if let subscription = listener.subscription {
                subscription.append(.native(.error(error)))
                subscription.finish()
            } else {
                retireIdleController(session, listener: listener, error: error)
            }
        }
    }

    /// Stops provider work no attempt could take, when the run service already settled its result:
    /// retires the exact controller, which denies its pending permissions and authorizes nothing.
    func stopUnadoptedProviderWork(for session: AgentTabSession, listener: ClaudeControllerEventListener) {
        guard controllerListeners[session.tabID] === listener, listener.isCurrent() else { return }
        retireProviderController(for: session)
        hostCapabilities.requestUIRefresh(session, true)
    }

    private func retireIdleController(
        _ session: AgentTabSession,
        listener: ClaudeControllerEventListener,
        error: String
    ) {
        guard controllerListeners[session.tabID] === listener, listener.isCurrent() else { return }
        session.appendItem(.error(error, sequenceIndex: session.nextSequenceIndex))
        session.runState = .failed
        session.isDirty = true
        hostCapabilities.scheduleSave(session)
        retireProviderController(for: session)
        hostCapabilities.requestUIRefresh(session, true)
    }

    @discardableResult
    private func retireProviderController(
        for session: AgentTabSession
    ) -> (task: Task<NativeAgentRuntimeSessionRef, Never>, generation: UUID?)? {
        let runID = session.runID
        let detached = prepareClaudeCancelSync(session)
        let retirement = beginClaudeResumeTransferIfNeeded(for: session, oldController: detached)
        if let runID {
            Task { await self.hostCapabilities.cleanupProviderRun(session, runID) }
        }
        return retirement
    }

    func hasTurnInFlight(for session: AgentTabSession) async -> Bool {
        guard let controller = session.claudeController else { return false }
        return await controller.hasTurnInFlight
    }

    func scheduleApplyCurrentClaudeModelAndEffortIfPossible(
        for session: AgentTabSession,
        reason: String
    ) {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              session.claudeController != nil
        else {
            return
        }
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            await applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: reason)
        }
    }

    /// With `onlyIfChanged`, nothing is sent when the process already holds what the session's
    /// model and effort resolve to.
    func applyCurrentClaudeModelAndEffortIfPossible(
        for session: AgentTabSession,
        reason: String,
        onlyIfChanged: Bool = false
    ) async {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              let controller = session.claudeController
        else {
            return
        }
        let model = effectiveClaudeModel(for: session)
        let effortLevel = currentClaudeEffortLevel(for: session)
        do {
            if onlyIfChanged {
                guard try await controller.reconcileModelAndEffort(model: model, effortLevel: effortLevel) else { return }
            } else {
                try await controller.applyModelAndEffort(model: model, effortLevel: effortLevel)
            }
            Self.flagSettingsLogger.debug(
                "Applied Claude flag settings for tab=\(session.tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public) model=\(model ?? "default", privacy: .public) effort=\(effortLevel.rawValue, privacy: .public)"
            )
        } catch {
            Self.flagSettingsLogger.error(
                "Failed applying Claude flag settings for tab=\(session.tabID.uuidString, privacy: .public) reason=\(reason, privacy: .public) model=\(model ?? "default", privacy: .public) effort=\(effortLevel.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func ensureClaudeToolTrackingIfNeeded(for session: AgentTabSession, runID: UUID) async {
        let handler = toolHandler(for: session)
        await handler.startTracking(runID: runID, session: session, clientNameHint: session.selectedAgent.mcpClientNameHint)
    }

    private func toolHandler(for session: AgentTabSession) -> ClaudeAgentToolTrackingHandler {
        if let existing = toolHandlerByTabID[session.tabID] {
            existing.hooks = toolTrackingHooks
            return existing
        }
        let handler = ClaudeAgentToolTrackingHandler(hooks: toolTrackingHooks)
        toolHandlerByTabID[session.tabID] = handler
        return handler
    }

    private func intentIsCurrent(
        _ intent: NativeSessionIntent,
        for session: AgentTabSession
    ) -> Bool {
        hostCapabilities.isSessionCurrent(session) && intent.isCurrent(for: session)
    }

    func runAttemptIsCurrent(
        _ ownership: AgentRunOwnership,
        runID: UUID,
        for session: AgentTabSession
    ) -> Bool {
        intentIsCurrent(
            .runAttempt(ownership: ownership, runID: runID),
            for: session
        )
    }

    func hasEstablishedRoute(runID: UUID, tabID: UUID) async -> Bool {
        #if DEBUG
            if let test_runRouteIsCommitted {
                return test_runRouteIsCommitted(runID, tabID)
            }
        #endif
        return await ServerNetworkManager.shared.isRunRouteAuthoritativelyCommitted(
            runID: runID,
            windowID: windowID,
            tabID: tabID
        )
    }

    func ensureClaudeNativeSession(
        session: AgentTabSession,
        intent: NativeSessionIntent
    ) async -> EnsureSessionOutcome {
        guard session.selectedAgent.usesClaudeNativeRuntime,
              intentIsCurrent(intent, for: session)
        else {
            return .superseded
        }

        switch intent {
        case .runAttempt:
            #if DEBUG
                test_runAttemptWillAwaitResumeTransfer?(session)
            #endif
            await awaitPendingClaudeResumeTransferIfNeeded(for: session)
        case .reconnect:
            guard !hasPendingResumeTransfer(for: session) else { return .superseded }
        }
        guard intentIsCurrent(intent, for: session) else { return .superseded }

        let runID = intent.runID
        let launchModelRaw = session.selectedModelRaw
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        let runtimePermission = effectiveClaudeRuntimePermission(for: session)
        let effectivePermissionMode = effectiveClaudePermissionResolution(
            for: session,
            selectedModelRaw: launchModelRaw,
            runtimePermission: runtimePermission
        ).effectiveMode
        let effectiveAllowNativeBashTool = runtimePermission.allowNativeBashTool
        let effectiveMCPStrictMode = runtimePermission.mcpStrictMode

        // If the session's Claude runtime variant or effective permission mode no
        // longer matches the controller, recycle it so the next process launches
        // with the correct backend environment and permission behavior.
        // Skip if a turn is still in flight — the mismatch persists and we will
        // recycle on the next idle call.
        let currentLaunchSettings = controllerLaunchSettingsByTabID[session.tabID]
        let runtimeVariantChanged = currentLaunchSettings.map { $0.runtimeVariant != runtimeVariant } ?? false
        let permissionModeChanged = currentLaunchSettings?.permissionMode != effectivePermissionMode
        let bashToolChanged = currentLaunchSettings?.allowNativeBashTool != effectiveAllowNativeBashTool
        let mcpStrictModeChanged = currentLaunchSettings?.mcpStrictMode != effectiveMCPStrictMode
        if let existingController = session.claudeController,
           runtimeVariantChanged || permissionModeChanged || bashToolChanged || mcpStrictModeChanged
        {
            let hasTurnInFlight = await existingController.hasTurnInFlight
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(existingController, for: session)
            else {
                return .superseded
            }
            guard !hasTurnInFlight else { return .ready }
            if case .reconnect = intent, runtimeVariantChanged {
                return .failed(message: "Claude reconnect requires a fresh session after the runtime provider changed.")
            }
            guard await recycleClaudeControllerForLaunchSettingsChange(
                session: session,
                intent: intent,
                existingController: existingController,
                runtimeVariantChanged: runtimeVariantChanged
            ) else { return .superseded }
        }

        let runtimeWorkspacePath: String?
        do {
            runtimeWorkspacePath = try workspacePathProvider(session)
        } catch {
            guard intentIsCurrent(intent, for: session) else { return .superseded }
            return .failed(message: Self.providerStartupFailureMessage(for: error))
        }

        if let existingController = session.claudeController,
           controllerLaunchSettingsByTabID[session.tabID]?.workspacePath != runtimeWorkspacePath
        {
            guard let detached = detachClaudeController(
                existingController,
                from: session,
                removeToolTracking: true
            ) else {
                return .superseded
            }
            _ = await retireClaudeController(
                detached,
                for: session,
                captureProviderSessionID: intent.allowsFreshStartRecovery
            )
            guard intentIsCurrent(intent, for: session) else { return .superseded }
        }

        if session.claudeController == nil {
            guard intentIsCurrent(intent, for: session) else { return .superseded }
            let launchSettings = ControllerLaunchSettings(
                runtimeVariant: runtimeVariant,
                workspacePath: runtimeWorkspacePath,
                permissionMode: effectivePermissionMode,
                allowNativeBashTool: effectiveAllowNativeBashTool,
                mcpStrictMode: effectiveMCPStrictMode
            )
            let createdController = attachNewClaudeController(
                to: session,
                runID: runID,
                launchSettings: launchSettings
            )
            await reconcileEventListener(for: session, controller: createdController)
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(createdController, for: session)
            else {
                if !sessionOwnsClaudeController(createdController, for: session) {
                    await createdController.shutdown()
                }
                return .superseded
            }
        }

        guard let controller = session.claudeController else { return .superseded }
        do {
            let model = effectiveClaudeModel(selectedModelRaw: launchModelRaw)
            let sessionRef = try await startOrResumeWithFallback(
                controller: controller,
                session: session,
                intent: intent,
                model: model,
                runtimeVariant: runtimeVariant,
                effectivePermissionMode: effectivePermissionMode,
                effectiveAllowNativeBashTool: effectiveAllowNativeBashTool,
                effectiveMCPStrictMode: effectiveMCPStrictMode
            )
            guard intentIsCurrent(intent, for: session) else { return .superseded }
            updateProviderSessionIDIfNeeded(sessionRef.sessionID, for: session)
            return .ready
        } catch ControllerLifecycleError.superseded {
            return .superseded
        } catch {
            guard intentIsCurrent(intent, for: session) else { return .superseded }
            return .failed(message: "Claude native start failed: \(error.localizedDescription)")
        }
    }

    private func hasEffectiveClaudeControllerLaunchSettingsMismatch(
        for session: AgentTabSession
    ) -> Bool {
        guard session.claudeController != nil else { return false }
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        let runtimeWorkspacePath: String?
        do {
            runtimeWorkspacePath = try workspacePathProvider(session)
        } catch {
            return true
        }
        let runtimePermission = effectiveClaudeRuntimePermission(for: session)
        let effectivePermissionMode = effectiveClaudePermissionResolution(
            for: session,
            selectedModelRaw: session.selectedModelRaw,
            runtimePermission: runtimePermission
        ).effectiveMode
        let expected = ControllerLaunchSettings(
            runtimeVariant: runtimeVariant,
            workspacePath: runtimeWorkspacePath,
            permissionMode: effectivePermissionMode,
            allowNativeBashTool: runtimePermission.allowNativeBashTool,
            mcpStrictMode: runtimePermission.mcpStrictMode
        )
        return controllerLaunchSettingsByTabID[session.tabID] != expected
    }

    /// What a steer can do now with the attached process. The flush asks only once the attempt has
    /// a registered turn, so a missing or unusable process is the one that turn ran in, and the
    /// steer is refused instead of starting another. A live process whose launch settings no longer
    /// match is restarted by the interrupt path's send, unless it still works on an earlier steer.
    /// Claude Code says how it takes a steer only in `system/init`, and it can't take one in before
    /// that frame, so waiting doesn't delay it.
    func steeringDelivery(for session: AgentTabSession) async -> SteerReadiness {
        guard let controller = session.claudeController else { return .refused }
        let support = await controller.steeringSupport
        // A controller replaced during the read is asked again.
        guard sessionOwnsClaudeController(controller, for: session) else { return .wait }
        if support != .unavailable, hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session) {
            return hasUnresolvedDirectSteer(session) ? .blockedByEarlierSteer : .ready(.interrupting)
        }
        switch support {
        case .duringReply:
            guard let installation = controllerListeners[session.tabID]?.liveInstallation(reading: controller) else {
                return .refused
            }
            return .ready(.duringReply(DirectSteerTarget(
                controllerID: ObjectIdentifier(controller as AnyObject),
                installation: installation
            )))
        case .interruptOnly:
            return .ready(.interrupting)
        case .undetermined:
            // With no turn in flight there is nothing to interrupt, and no reason to wait.
            return await controller.hasTurnInFlight ? .wait : .ready(.interrupting)
        case .unavailable:
            return .refused
        }
    }

    /// Whether a steer written into a running reply still waits for its answer or its rejection.
    /// Every other turn the attempt expects is a host input that supersedes the work before it, or
    /// one that Claude Code started by itself.
    private func hasUnresolvedDirectSteer(_ session: AgentTabSession) -> Bool {
        let providerTurnIDs = controllerListeners[session.tabID]?.transportProviderTurnIDs ?? []
        return !session.claudeExpectedTurnIDs
            .subtracting(session.claudeSupersedingHostTurnIDs)
            .isSubset(of: providerTurnIDs)
    }

    private func effectiveClaudeRuntimeVariantChanged(
        for session: AgentTabSession
    ) -> Bool {
        let runtimeVariant = session.selectedAgent.claudeRuntimeVariant ?? .standard
        return controllerLaunchSettingsByTabID[session.tabID].map { $0.runtimeVariant != runtimeVariant } ?? false
    }

    /// Returns whether the caller may go on and start the replacement.
    private func recycleClaudeControllerForLaunchSettingsChange(
        session: AgentTabSession,
        intent: NativeSessionIntent,
        existingController: any NativeAgentRuntimeControlling,
        runtimeVariantChanged: Bool
    ) async -> Bool {
        // Between two replies, the policy of the run start covers the replacement.
        let duringReply = session.activeRunOwnership != nil && session.claudeAttemptHasRegisteredTurn
        if duringReply {
            // Done while the old process has its route, so the old wait can't revoke the new policy.
            await session.claudeBootstrapLease?.settleRouting()
            guard intentIsCurrent(intent, for: session) else { return false }
        }
        guard let detached = detachClaudeController(
            existingController,
            from: session,
            removeToolTracking: true
        ) else {
            return false
        }
        if runtimeVariantChanged {
            // Provider session IDs are backend-specific. Reusing a standard Claude
            // session when switching to CC Moonshot/CC Zai/CC Custom can keep the
            // old process/session alive and bypass the compatible backend env.
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
            session.isDirty = true
            hostCapabilities.scheduleSave(session)
        }
        let retired = await retireClaudeController(
            detached,
            for: session,
            captureProviderSessionID: !runtimeVariantChanged
        )
        guard duringReply else { return intentIsCurrent(intent, for: session) }
        // Hiding Agent Mode also makes `retired` false. The replacement then starts without a policy.
        guard retired else { return intentIsCurrent(intent, for: session) && session.claudeController == nil }
        return await installReplacementPolicy(for: session, intent: intent)
    }

    /// Gives the run's next process a connection policy, unless the lease declines. Returns false and
    /// leaves no policy behind when the intent has ended or the session has another controller.
    private func installReplacementPolicy(for session: AgentTabSession, intent: NativeSessionIntent) async -> Bool {
        func mayStartNext() -> Bool {
            intentIsCurrent(intent, for: session) && session.claudeController == nil
        }
        guard mayStartNext() else { return false }
        guard case let .runAttempt(ownership, runID) = intent,
              let lease = session.claudeBootstrapLease,
              let policyID = await lease.reinstallPolicyForReplacementProcess(runID: runID)
        else { return mayStartNext() }
        guard mayStartNext() else {
            await lease.removeReplacementPolicy(policyID)
            return false
        }
        session.claudeReplacementPolicy = (ownership.attemptID, policyID)
        return true
    }

    /// Creates a controller for `runID` and attaches it to `session` with `launchSettings`. Every
    /// attach arms the idle timer for the new controller.
    private func attachNewClaudeController(
        to session: AgentTabSession,
        runID: UUID,
        launchSettings: ControllerLaunchSettings
    ) -> any NativeAgentRuntimeControlling {
        let controller = claudeControllerFactory(
            runID,
            session.tabID,
            windowID,
            launchSettings
        )
        invalidateControllerRetirement(for: session)
        session.claudeController = controller
        controllerLaunchSettingsByTabID[session.tabID] = launchSettings
        armClaudeIdleTimer(for: session)
        return controller
    }

    /// With `preservingAttemptEvents`, a run attempt holding the event inbox keeps it for the
    /// replacement controller; otherwise the listener retires with the controller.
    private func detachClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        from session: AgentTabSession,
        removeToolTracking: Bool,
        preservingAttemptEvents: Bool = true
    ) -> DetachedClaudeController? {
        guard sessionOwnsClaudeController(controller, for: session) else { return nil }
        let toolHandler = removeToolTracking ? toolHandlerByTabID.removeValue(forKey: session.tabID) : nil
        let pendingPermissionIDs = openClaudePermissionIDs(for: session)
        clearClaudeControllerLaunchMetadata(for: session, preservingAttemptEvents: preservingAttemptEvents)
        return DetachedClaudeController(
            binding: session.persistentSessionBindingIdentity,
            controller: controller,
            toolHandler: toolHandler,
            pendingPermissionIDs: pendingPermissionIDs
        )
    }

    /// Permission requests of the attached process that nobody answered: the ones the listener saw
    /// and the one the session shows.
    private func openClaudePermissionIDs(for session: AgentTabSession) -> [String] {
        var ids = controllerListeners[session.tabID]?.openApprovalIDs ?? []
        if let approval = session.pendingApproval, case let .claudeControl(id) = approval.requestID, !ids.contains(id) {
            ids.append(id)
        }
        return ids
    }

    private func clearClaudeControllerLaunchMetadata(
        for session: AgentTabSession,
        preservingAttemptEvents: Bool = false
    ) {
        abandonedStreamTabIDs.remove(session.tabID)
        if preservingAttemptEvents,
           let listener = controllerListeners[session.tabID],
           listener.subscription != nil
        {
            // Provider turns of the retired process never complete, so they stop holding the
            // attempt open. That includes a completed turn whose completion the attempt hasn't read,
            // because the transport's unread events are dropped.
            let retiredTurnIDs = listener.providerTurnIDs
                .union(listener.transportProviderTurnIDs.intersection(session.claudeExpectedTurnIDs))
            let retiredProtectedIDs = session.claudeSupersedingProtectedTurnIDs.intersection(retiredTurnIDs)
            session.claudeExpectedTurnIDs.subtract(retiredTurnIDs)
            session.claudeSupersedingProtectedTurnIDs.subtract(retiredTurnIDs)
            session.claudeLiveSuccessorTurnIDs.subtract(retiredTurnIDs)
            session.pendingSupersedingTurnCompletions = max(
                0,
                session.pendingSupersedingTurnCompletions - retiredProtectedIDs.count
            )
            listener.detachTransport()
        } else {
            controllerListeners.removeValue(forKey: session.tabID)?.retire()
        }
        session.claudeController = nil
        controllerLaunchSettingsByTabID.removeValue(forKey: session.tabID)
    }

    private func stopToolTracking(
        _ detached: DetachedClaudeController,
        for session: AgentTabSession
    ) async {
        await detached.toolHandler?.stopTracking(for: session)
    }

    @discardableResult
    private func retireClaudeController(
        _ detached: DetachedClaudeController,
        for session: AgentTabSession,
        captureProviderSessionID: Bool
    ) async -> Bool {
        let generation = UUID()
        controllerRetirementGenerationByTabID[session.tabID] = generation
        if captureProviderSessionID {
            let sessionRef = await detached.controller.currentSessionRef()
            if controllerRetirementGenerationByTabID[session.tabID] == generation,
               session.claudeController == nil
            {
                updateProviderSessionIDIfNeeded(
                    sessionRef.sessionID,
                    for: session
                )
            }
        }
        await detached.controller.shutdown()
        await stopToolTracking(detached, for: session)
        guard controllerRetirementGenerationByTabID[session.tabID] == generation else {
            return false
        }
        controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
        return true
    }

    private func invalidateControllerRetirement(for session: AgentTabSession) {
        controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
    }

    // MARK: - Idle provider shutdown

    /// Arms the tab's idle timer for the controller attached now, replacing any earlier timer.
    /// Runs when a controller is attached and when a run's terminal commits, so a deadline set at
    /// attach cannot pass moments after a long run ends.
    func armClaudeIdleTimer(for session: AgentTabSession) {
        // A terminal from a session object the tab has replaced must not cancel or replace the
        // current session's timer.
        guard hostCapabilities.isSessionCurrent(session) else { return }
        guard session.selectedAgent.usesClaudeNativeRuntime,
              let controller = session.claudeController,
              let interval = idleProviderShutdownInterval()
        else {
            idleTimers.cancel(session.tabID)
            return
        }
        let anchor = idleClock.now()
        scheduleClaudeIdleTimer(
            IdleTimerArm(
                controllerID: ObjectIdentifier(controller as AnyObject),
                anchor: anchor,
                deadline: anchor + interval
            ),
            for: session
        )
    }

    private func idleProviderShutdownInterval() -> Duration? {
        GlobalSettingsStore.idleProviderShutdownInterval(minutes: idleProviderShutdownMinutes())
    }

    /// Stores the timer task, cancelling the one it replaces. The task only checks and hands an
    /// idle controller to the resume transfer. It never awaits a shutdown, so cancelling or
    /// replacing it cannot cut a retirement short.
    private func scheduleClaudeIdleTimer(_ arm: IdleTimerArm, for session: AgentTabSession) {
        let tabID = session.tabID
        let clock = idleClock
        idleTimers.set(tabID, token: arm.token, task: Task { @MainActor [weak self, weak session] in
            do {
                try await clock.sleepUntil(arm.deadline)
            } catch {
                self?.idleTimers.remove(tabID, ifToken: arm.token)
                return
            }
            await self?.handleClaudeIdleDeadline(arm, tabID: tabID, session: session)
        })
    }

    private func handleClaudeIdleDeadline(
        _ firedArm: IdleTimerArm,
        tabID: UUID,
        session: AgentTabSession?
    ) async {
        guard idleTimers.hasTask(for: tabID, token: firedArm.token) else {
            reportIdleTimerOutcome(.stale, tabID: tabID)
            return
        }
        guard let session else {
            idleTimers.remove(tabID, ifToken: firedArm.token)
            reportIdleTimerOutcome(.ended, tabID: tabID)
            return
        }
        var arm = firedArm
        guard let checked = settleClaudeIdleCheck(&arm, for: session) else { return }
        let probe = await checked.controller.idleProbe()
        // A submission admitted during the probe holds a startup ticket, which this check sees.
        guard let interval = settleClaudeIdleCheck(&arm, for: session)?.interval else { return }
        if probe.turnInFlight {
            rearmClaudeIdleTimer(arm, at: idleClock.now() + interval, for: session)
            return
        }
        let now = idleClock.now()
        let capDeadline = arm.anchor + Self.backgroundTaskKeepAliveCap
        // A live background task keeps the process until the task ends or the cap passes. The
        // re-arm never runs past the cap.
        if probe.hasLiveBackgroundTasks, capDeadline > now {
            Self.idleLogger.debug(
                "Keeping idle Claude process for tab=\(session.tabID.uuidString, privacy: .public) blocker=\(AgentProviderRetirementBlocker.backgroundTasks.rawValue, privacy: .public)"
            )
            rearmClaudeIdleTimer(arm, at: min(now + interval, capDeadline), for: session)
            return
        }
        retireIdleClaudeController(
            checked.controller,
            arm: arm,
            interval: interval,
            liveBackgroundTasksAtCap: probe.hasLiveBackgroundTasks,
            session: session
        )
    }

    /// Runs the deadline checks. When one fails, it ends or re-arms the timer and returns nil.
    /// Otherwise it returns the controller that may be probed or retired, and the current interval.
    private func settleClaudeIdleCheck(
        _ arm: inout IdleTimerArm,
        for session: AgentTabSession
    ) -> (controller: any NativeAgentRuntimeControlling, interval: Duration)? {
        guard idleTimers.hasTask(for: session.tabID, token: arm.token) else {
            reportIdleTimerOutcome(.stale, tabID: session.tabID)
            return nil
        }
        guard hostCapabilities.isSessionCurrent(session),
              session.selectedAgent.usesClaudeNativeRuntime,
              let controller = session.claudeController,
              ObjectIdentifier(controller as AnyObject) == arm.controllerID,
              let interval = idleProviderShutdownInterval()
        else {
            idleTimers.remove(session.tabID, ifToken: arm.token)
            reportIdleTimerOutcome(.ended, tabID: session.tabID)
            return nil
        }
        let now = idleClock.now()
        let settingDeadline = arm.anchor + interval
        if settingDeadline > now {
            // The setting grew after the timer was armed: wait out the rest, counted from the anchor.
            rearmClaudeIdleTimer(arm, at: settingDeadline, for: session)
            return nil
        }
        if let blocker = claudeIdleRetirementBlocker(for: session) {
            if blocker == .missingProviderSessionID, !arm.loggedMissingProviderSessionID {
                arm.loggedMissingProviderSessionID = true
                Self.idleLogger.notice(
                    "Keeping idle Claude process for tab=\(session.tabID.uuidString, privacy: .public): no provider session ID to resume"
                )
            }
            Self.idleLogger.debug(
                "Keeping idle Claude process for tab=\(session.tabID.uuidString, privacy: .public) blocker=\(blocker.rawValue, privacy: .public)"
            )
            rearmClaudeIdleTimer(arm, at: now + interval, for: session)
            return nil
        }
        return (controller, interval)
    }

    private func claudeIdleRetirementBlocker(for session: AgentTabSession) -> AgentProviderRetirementBlocker? {
        if let blocker = AgentProviderRetirement.sharedBlocker(
            for: session,
            hasActiveMCPTools: hasActiveMCPTools,
            hasActiveChildAgentRunWaits: hasActiveChildAgentRunWaits
        ) {
            return blocker
        }
        // Work Claude Code started by itself is busy from its first event until its run publishes.
        if hasPendingProviderWork(for: session) {
            return .providerBusy
        }
        if hasPendingResumeTransfer(for: session) {
            return .resumeTransfer
        }
        if session.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            return .missingProviderSessionID
        }
        return nil
    }

    /// Re-arming is the timer task's last step: storing the new task cancels the running one.
    private func rearmClaudeIdleTimer(
        _ arm: IdleTimerArm,
        at deadline: ContinuousClock.Instant,
        for session: AgentTabSession
    ) {
        reportIdleTimerOutcome(.rearmed, tabID: session.tabID)
        scheduleClaudeIdleTimer(arm.rearmed(at: deadline), for: session)
    }

    /// Retires an idle controller through `beginClaudeRetirement`, keeping the timer's anchor and
    /// outcome reporting.
    private func retireIdleClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        arm: IdleTimerArm,
        interval: Duration,
        liveBackgroundTasksAtCap: Bool,
        session: AgentTabSession
    ) {
        guard beginClaudeRetirement(session, expectedController: controller) != nil else {
            idleTimers.remove(session.tabID, ifToken: arm.token)
            reportIdleTimerOutcome(.ended, tabID: session.tabID)
            return
        }
        let idleSeconds = arm.anchor.duration(to: idleClock.now()).components.seconds
        Self.idleLogger.notice(
            "Retiring idle Claude process for tab=\(session.tabID.uuidString, privacy: .public) idleSeconds=\(idleSeconds) intervalSeconds=\(interval.components.seconds) liveBackgroundTasksAtCap=\(liveBackgroundTasksAtCap)"
        )
        reportIdleTimerOutcome(.retired, tabID: session.tabID)
    }

    /// Detaches `expectedController` and hands it to a resume transfer in one main-actor slice, and
    /// ends the tab's idle timer. The returned transfer finishes once the old process has shut down.
    /// The next run attempt waits for it and starts its new process, with `--resume`, only after
    /// this one has exited. Returns nil when `expectedController` is no longer the session's.
    func beginClaudeRetirement(
        _ session: AgentTabSession,
        expectedController: any NativeAgentRuntimeControlling
    ) -> Task<NativeAgentRuntimeSessionRef, Never>? {
        invalidateControllerRetirement(for: session)
        let runID = session.runID
        guard let detached = detachClaudeController(
                  expectedController,
                  from: session,
                  removeToolTracking: true
              ),
              let transfer = beginClaudeResumeTransferIfNeeded(for: session, oldController: detached)
        else {
            return nil
        }
        if let runID {
            session.clearRunID(ifCurrent: runID)
        }
        idleTimers.cancel(session.tabID)
        if let generation = transfer.generation {
            // Installs the captured provider session ID even if no message follows. It waits on
            // this transfer only and never drains the retired list, because a reset or provider
            // switch moves the transfer there, and the next run attempt must find it there and
            // wait for this process to exit.
            Task { @MainActor [self, session] in
                await finishPendingClaudeResumeTransfer(transfer.task, generation: generation, for: session)
            }
        }
        return transfer.task
    }

    /// The tab's pending resume transfer. The retired list is left out: a transfer moved there by a
    /// reset or provider switch belongs to a conversation the session no longer resumes.
    func pendingClaudeRetirementTask(for tabID: UUID) -> Task<NativeAgentRuntimeSessionRef, Never>? {
        pendingResumeTransferTasksByTabID[tabID]
    }

    private func reportIdleTimerOutcome(_ outcome: IdleTimerOutcome, tabID: UUID) {
        #if DEBUG
            test_idleTimerOutcomeObserver?(tabID, outcome)
        #endif
    }

    #if DEBUG
        func test_discardRuntimeState(for session: AgentTabSession) {
            controllerListeners.removeValue(forKey: session.tabID)?.retire()
            abandonedStreamTabIDs.remove(session.tabID)
            withdrawnProviderRetirementsByTabID.removeValue(forKey: session.tabID)
            session.claudeController = nil
            controllerLaunchSettingsByTabID.removeValue(forKey: session.tabID)
            controllerRetirementGenerationByTabID.removeValue(forKey: session.tabID)
            pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)?.cancel()
            pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
            let retiredTasks = retiredResumeTransferTasksByTabID.removeValue(forKey: session.tabID) ?? []
            retiredTasks.forEach { $0.cancel() }
            if let toolHandler = toolHandlerByTabID.removeValue(forKey: session.tabID) {
                Task { await toolHandler.stopTracking(for: session) }
            }
        }

        func test_setControllerLaunchSettings(
            _ settings: ControllerLaunchSettings,
            for session: AgentTabSession
        ) {
            if session.claudeController != nil {
                invalidateControllerRetirement(for: session)
            }
            controllerLaunchSettingsByTabID[session.tabID] = settings
        }

        func test_controllerLaunchSettings(
            for session: AgentTabSession
        ) -> ControllerLaunchSettings? {
            controllerLaunchSettingsByTabID[session.tabID]
        }

        /// The run ID the tab's MCP tool tracking follows, or nil when nothing is tracked.
        func test_trackedToolRunID(for session: AgentTabSession) -> UUID? {
            toolHandlerByTabID[session.tabID]?.currentTrackedRunID
        }

        /// The process failure the tab's listener recorded while no attempt read its inbox.
        func test_providerRuntimeFailure(for session: AgentTabSession) -> String? {
            controllerListeners[session.tabID]?.runtimeFailure
        }

        /// Whether the tab's listener is still asking the run service to adopt a provider turn.
        func test_providerAdoptionInFlight(for session: AgentTabSession) -> Bool {
            controllerListeners[session.tabID]?.adoptionTask != nil
        }

        func test_hasPendingOrRetiredResumeTransfers(
            for session: AgentTabSession
        ) -> Bool {
            hasPendingResumeTransfer(for: session)
                || pendingResumeTransferGenerationByTabID[session.tabID] != nil
        }
    #endif

    private func sessionOwnsClaudeController(
        _ controller: any NativeAgentRuntimeControlling,
        for session: AgentTabSession
    ) -> Bool {
        guard let currentController = session.claudeController else { return false }
        return ObjectIdentifier(currentController as AnyObject) == ObjectIdentifier(controller as AnyObject)
    }

    private func startOrResumeWithFallback(
        controller: any NativeAgentRuntimeControlling,
        session: AgentTabSession,
        intent: NativeSessionIntent,
        model: String?,
        runtimeVariant: ClaudeCodeRuntimeVariant,
        effectivePermissionMode: String,
        effectiveAllowNativeBashTool: Bool?,
        effectiveMCPStrictMode: Bool?
    ) async throws -> NativeAgentRuntimeSessionRef {
        let existingSessionID = session.providerSessionID
        let systemPromptOverride = agentModeSystemPromptOverride(for: session)
        let effortLevel = currentClaudeEffortLevel(for: session)

        // Starts `controller`, resuming `sessionID` unless it is nil. Throws `superseded` when the
        // intent or the controller is no longer the session's once the start returns.
        func start(
            _ controller: any NativeAgentRuntimeControlling,
            resuming sessionID: String?
        ) async throws -> NativeAgentRuntimeSessionRef {
            let result: Result<NativeAgentRuntimeSessionRef, Error>
            do {
                result = try await .success(controller.startOrResume(
                    existingSessionID: sessionID,
                    model: model,
                    effortLevel: effortLevel,
                    systemPromptOverride: systemPromptOverride
                ))
            } catch {
                result = .failure(error)
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                throw ControllerLifecycleError.superseded
            }
            return try result.get()
        }

        // Shuts down the session's `failed` controller and attaches a new one with the same
        // launch settings. A replacement is still the same canonical run attempt: it reuses the
        // attempt's process identity, and the previous provider identity stays until a start
        // succeeds. The tab's MCP tool tracking is keyed by that run ID, so it stays running.
        func replace(
            _ failed: any NativeAgentRuntimeControlling
        ) async throws -> any NativeAgentRuntimeControlling {
            guard intentIsCurrent(intent, for: session),
                  let detached = detachClaudeController(
                      failed,
                      from: session,
                      removeToolTracking: false
                  )
            else {
                throw ControllerLifecycleError.superseded
            }
            await detached.controller.shutdown()
            guard await installReplacementPolicy(for: session, intent: intent) else {
                throw ControllerLifecycleError.superseded
            }
            let launchSettings = try ControllerLaunchSettings(
                runtimeVariant: runtimeVariant,
                workspacePath: workspacePathProvider(session),
                permissionMode: effectivePermissionMode,
                allowNativeBashTool: effectiveAllowNativeBashTool,
                mcpStrictMode: effectiveMCPStrictMode
            )
            let replacement = attachNewClaudeController(
                to: session,
                runID: intent.runID,
                launchSettings: launchSettings
            )
            await reconcileEventListener(for: session, controller: replacement)
            guard intentIsCurrent(intent, for: session), sessionOwnsClaudeController(replacement, for: session) else {
                throw ControllerLifecycleError.superseded
            }
            return replacement
        }

        do {
            return try await start(controller, resuming: existingSessionID)
        } catch {
            guard intent.allowsFreshStartRecovery,
                  isRecoverableResumeFailure(after: error, existingSessionID: existingSessionID)
            else {
                throw error
            }
        }

        // A resume can fail for a reason that does not recur, so it gets one more try on a new
        // process before the conversation is given up.
        let retryController = try await replace(controller)
        do {
            return try await start(retryController, resuming: existingSessionID)
        } catch {
            guard isRecoverableResumeFailure(after: error, existingSessionID: existingSessionID) else {
                throw error
            }
        }

        await hostCapabilities.stageClaudeResumeRecoveryHandoff(session)
        let freshController = try await replace(retryController)
        let sessionRef = try await start(freshController, resuming: nil)
        session.appendItem(
            AgentChatItem.system(
                Self.resumeFallbackNotice,
                sequenceIndex: session.nextSequenceIndex
            )
        )
        session.isDirty = true
        hostCapabilities.requestUIRefresh(session, true)
        hostCapabilities.scheduleSave(session)
        return sessionRef
    }

    private static func providerStartupFailureMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return description
        }
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? String(describing: error) : description
    }

    private func isRecoverableResumeFailure(
        after error: Error,
        existingSessionID: String?
    ) -> Bool {
        guard
            let existingSessionID,
            !existingSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let controllerError = error as? NativeAgentRuntimeControllerError
        else {
            return false
        }
        switch controllerError {
        // A controller startup or handshake failure while resuming an existing
        // Claude session gets one retry with the same session ID, then a fresh
        // start with a transcript handoff, instead of failing the run. Fresh
        // starts do not take this path because they have no existing session ID.
        case .processNotRunning,
             .inputWriteFailed,
             .initializationFailed,
             .invalidControlResponse,
             .controlRequestTimedOut:
            return true
        case .liveModelSwitchRequiresRestart,
             .steeringDuringReplyUnsupported,
             .cancelledBeforeWrite:
            return false
        }
    }

    private func awaitSteeringInterruptSafePoint(
        session: AgentTabSession,
        runID: UUID,
        handler: ClaudeAgentToolTrackingHandler,
        timeoutSeconds: TimeInterval? = nil
    ) async -> SteeringInterruptSafePointResult {
        let effectiveTimeoutSeconds = timeoutSeconds ?? steeringInterruptSafePointTimeoutSeconds
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(effectiveTimeoutSeconds * 1000)))
        while true {
            guard session.runID == runID, session.runState.isActive else {
                return .cancelled
            }

            do {
                if let awaitNoActiveMCPTools {
                    let reachedLocalIdle = try await awaitOperationUntilDeadline(deadline: deadline) {
                        try await awaitNoActiveMCPTools(runID)
                    }
                    guard reachedLocalIdle else {
                        let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                        let localCount = toolEndedCount(runID)
                        let stillActive = hasActiveMCPTools(runID) || hasActiveChildAgentRunWaits(runID)
                        logSteeringInterruptSafePointTimeout(
                            runID: runID,
                            snapshot: snapshot,
                            localCount: localCount,
                            stillActive: stillActive
                        )
                        return .timedOut(snapshot: snapshot, localCount: localCount, stillActive: stillActive)
                    }
                }

                let requiredAckCount = toolEndedCount(runID)
                let reachedAckParity = try await awaitOperationUntilDeadline(deadline: deadline) {
                    try await handler.awaitExplicitProviderToolResultAcks(
                        for: runID,
                        atLeast: requiredAckCount
                    )
                }
                let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                let currentLocalCount = toolEndedCount(runID)
                let ordinaryMCPActive = hasActiveMCPTools(runID)
                let childWaitActive = hasActiveChildAgentRunWaits(runID)
                let stillActive = ordinaryMCPActive || childWaitActive

                guard reachedAckParity else {
                    logSteeringInterruptSafePointTimeout(
                        runID: runID,
                        snapshot: snapshot,
                        localCount: currentLocalCount,
                        stillActive: stillActive
                    )
                    return .timedOut(snapshot: snapshot, localCount: currentLocalCount, stillActive: stillActive)
                }

                if !stillActive,
                   currentLocalCount == requiredAckCount,
                   snapshot.ackCount >= requiredAckCount
                {
                    await Task.yield()
                    return .ready
                }

                guard ContinuousClock.now < deadline else {
                    logSteeringInterruptSafePointTimeout(
                        runID: runID,
                        snapshot: snapshot,
                        localCount: currentLocalCount,
                        stillActive: stillActive
                    )
                    return .timedOut(snapshot: snapshot, localCount: currentLocalCount, stillActive: stillActive)
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch is CancellationError {
                return .cancelled
            } catch {
                let snapshot = handler.explicitProviderToolResultAckSnapshot(for: runID)
                let localCount = toolEndedCount(runID)
                let stillActive = hasActiveMCPTools(runID) || hasActiveChildAgentRunWaits(runID)
                logSteeringInterruptSafePointTimeout(
                    runID: runID,
                    snapshot: snapshot,
                    localCount: localCount,
                    stillActive: stillActive,
                    error: error
                )
                return .timedOut(snapshot: snapshot, localCount: localCount, stillActive: stillActive)
            }
        }
    }

    private func awaitOperationUntilDeadline(
        deadline: ContinuousClock.Instant,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws -> Bool {
        guard ContinuousClock.now < deadline else { return false }
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                try await operation()
                return true
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return false
            }
            let result = try await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func logSteeringInterruptSafePointTimeout(
        runID: UUID,
        snapshot: ClaudeAgentToolTrackingHandler.ExplicitProviderToolResultAckSnapshot,
        localCount: Int,
        stillActive: Bool,
        error: Error? = nil
    ) {
        let recent = snapshot.recentObservations.map { observation in
            "\(observation.toolName)#\(observation.invocationID?.uuidString ?? "nil"):\(observation.reason):\(observation.ackCountAfterEvent)"
        }.joined(separator: ", ")
        let errorDescription = error.map { String(describing: $0) } ?? "none"
        Self.logger.error(
            "Claude steering safe-point timed out runID=\(runID.uuidString, privacy: .public) localCount=\(localCount) ackCount=\(snapshot.ackCount) stillActive=\(stillActive) trackedRunID=\(snapshot.trackedRunID?.uuidString ?? "nil", privacy: .public) recent=\(recent, privacy: .public) error=\(errorDescription, privacy: .public)"
        )
    }

    /// `isSteerForRunningAttempt` marks a steer for an attempt whose turn already runs in the
    /// attached process. The send then needs that process attached and able to take a message, and
    /// reports `targetLost` without a write when it isn't. It never starts a process; a restart for
    /// changed launch settings is the only way it gets another. A steer's failure adds no error
    /// row, because the flush that sent the steer adds one worded for its sender.
    ///
    /// `inputAttemptChanged` receives `true` right before the input is written. A failure reported
    /// after that is uncertain: Claude Code may have received the input.
    @discardableResult
    func sendClaudeNativeMessage(
        session: AgentTabSession,
        text: String,
        attachments _: [AgentImageAttachment],
        intent: NativeSessionIntent,
        isSteerForRunningAttempt: Bool = false,
        inputAttemptChanged: (@MainActor (Bool) -> Void)? = nil
    ) async -> NativeSendOutcome {
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        var handler = toolHandler(for: session)
        handler.resetTurnState(for: session)

        for pass in 0 ..< 3 {
            // Every pass after the first follows a restart that replaced the process on purpose.
            var joinedController: (any NativeAgentRuntimeControlling)?
            if isSteerForRunningAttempt, pass == 0 {
                let runningController = session.claudeController
                let support = await runningController?.steeringSupport
                guard intentIsCurrent(intent, for: session) else { return .superseded }
                guard let runningController, let support, support != .unavailable,
                      sessionOwnsClaudeController(runningController, for: session)
                else {
                    return .targetLost
                }
                joinedController = runningController
            }
            // A process that matches the launch settings is already started and has its session ID,
            // and a resume transfer pending for an earlier process doesn't affect it.
            if joinedController == nil || hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session) {
                switch await ensureClaudeNativeSession(session: session, intent: intent) {
                case .ready:
                    break
                case let .failed(message):
                    return recordSendFailure(message, session: session, intent: intent, isSteer: isSteerForRunningAttempt)
                case .superseded:
                    return .superseded
                }
            }
            guard intentIsCurrent(intent, for: session),
                  let controller = session.claudeController
            else {
                return .superseded
            }

            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session) {
                guard await interruptClaudeTurnIfNeeded(
                    session: session,
                    controller: controller,
                    handler: handler
                ) else {
                    guard intentIsCurrent(intent, for: session),
                          sessionOwnsClaudeController(controller, for: session)
                    else {
                        return .superseded
                    }
                    return recordSendFailure(
                        "Claude native send failed because the active turn could not be interrupted safely.",
                        session: session,
                        intent: intent,
                        isSteer: isSteerForRunningAttempt
                    )
                }
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session),
                      await recycleClaudeControllerForLaunchSettingsChange(
                          session: session,
                          intent: intent,
                          existingController: controller,
                          runtimeVariantChanged: effectiveClaudeRuntimeVariantChanged(for: session)
                      ) else { return .superseded }
                await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
                handler = toolHandler(for: session)
                continue
            }

            let hasActiveSession = await controller.hasActiveSession
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }
            guard hasActiveSession else {
                return recordSendFailure(
                    "Claude native send failed because the provider session is not active.",
                    session: session,
                    intent: intent,
                    isSteer: isSteerForRunningAttempt
                )
            }

            guard await interruptClaudeTurnIfNeeded(
                session: session,
                controller: controller,
                handler: handler
            ) else {
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    return .superseded
                }
                return recordSendFailure(
                    "Claude native send failed because the active turn could not be interrupted safely.",
                    session: session,
                    intent: intent,
                    isSteer: isSteerForRunningAttempt
                )
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                return .superseded
            }

            // The listener reads the stream before the send: an exit or a stream replacement since
            // the last send may have left it on a stream the controller no longer writes to. A steer
            // that joins the process its attempt's own send started skips this. That send installed
            // the listener, and if the process has exited since, a new stream would take the attempt
            // off the one that ended. The controller refuses the write instead.
            if controller !== joinedController {
                await reconcileEventListener(for: session, controller: controller)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    return .superseded
                }
            }

            // A running process keeps the effort it was last sent, and a model list another session
            // reported since then can change the one the composer shows. A failure is logged and
            // the turn goes out anyway.
            if session.selectedAgent == .claudeCode {
                await applyCurrentClaudeModelAndEffortIfPossible(for: session, reason: "before_turn", onlyIfChanged: true)
                guard intentIsCurrent(intent, for: session),
                      sessionOwnsClaudeController(controller, for: session)
                else {
                    return .superseded
                }
            }

            // This is the final launch-settings validation before dispatch. There is
            // intentionally no suspension between this check and sendUserMessage, so a
            // Safe Managed tightening cannot enqueue a turn on the stale controller.
            if hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session) {
                guard await recycleClaudeControllerForLaunchSettingsChange(
                    session: session,
                    intent: intent,
                    existingController: controller,
                    runtimeVariantChanged: effectiveClaudeRuntimeVariantChanged(for: session)
                ) else { return .superseded }
                await ensureClaudeToolTrackingIfNeeded(for: session, runID: intent.runID)
                handler = toolHandler(for: session)
                continue
            }

            return await writeClaudeInput(
                text,
                delivery: .standard,
                controller: controller,
                session: session,
                intent: intent,
                isSteer: isSteerForRunningAttempt,
                inputAttemptChanged: inputAttemptChanged
            )
        }

        return recordSendFailure(
            "Claude native send failed because launch settings changed repeatedly before dispatch.",
            session: session,
            intent: intent,
            isSteer: isSteerForRunningAttempt
        )
    }

    /// Writes a steer into the reply of the process it was chosen for, without interrupting it.
    /// `inputAttemptChanged` receives `true` right before the write, and `false` again when nothing
    /// was written.
    ///
    /// The steer goes to `target` or nowhere. When another controller is attached, the stream it
    /// was chosen for ended, or the launch settings changed, it reports `targetLost` without a
    /// write, so it can come back. A failure adds no error row, because the flush that sent the
    /// steer adds one worded for its sender. It never starts, replaces, or interrupts a process,
    /// never answers an open approval, and leaves tool tracking and running provider turns as they
    /// are, because the steer joins that work instead of stopping it.
    func deliverSteerDuringReply(
        session: AgentTabSession,
        text: String,
        target: DirectSteerTarget,
        intent: NativeSessionIntent,
        inputAttemptChanged: (@MainActor (Bool) -> Void)?
    ) async -> NativeSendOutcome {
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        // No suspension separates these checks from the write.
        guard let controller = session.claudeController,
              ObjectIdentifier(controller as AnyObject) == target.controllerID,
              controllerListeners[session.tabID]?.readsLiveStream(target.installation) == true,
              !hasEffectiveClaudeControllerLaunchSettingsMismatch(for: session)
        else {
            return .targetLost
        }
        return await writeClaudeInput(
            text,
            delivery: .duringReply,
            controller: controller,
            session: session,
            intent: intent,
            isSteer: true,
            inputAttemptChanged: inputAttemptChanged
        )
    }

    /// Writes `text` to `controller` and records the input, for both ways of sending. Only a
    /// standard input supersedes the work before it, so only it protects the provider turns read
    /// before it. A failure that wrote nothing reports `false` to `inputAttemptChanged` before
    /// anything checks who owns the run; any other failure may have reached Claude Code.
    private func writeClaudeInput(
        _ text: String,
        delivery: NativeAgentRuntimeMessageDelivery,
        controller: any NativeAgentRuntimeControlling,
        session: AgentTabSession,
        intent: NativeSessionIntent,
        isSteer: Bool,
        inputAttemptChanged: (@MainActor (Bool) -> Void)?
    ) async -> NativeSendOutcome {
        do {
            let outboundText = hostCapabilities.prependPendingHandoff(text, session)
            let handoff = session.pendingHandoff
            let instructions = agentModeInstructionInjection(for: session)
            let providerBoundText = providerBoundUserMessage(outboundText, instructions: instructions)
            // The attempt reads nothing until the input's ID is recorded, so a completion that
            // arrives during the send can't reach it before the ID it answers.
            let inputInbox = controllerListeners[session.tabID]?.subscription
            if delivery == .standard, let inputInbox {
                protectProviderTurnsPrecedingInput(inputInbox, session: session)
            }
            inputInbox?.beginInputHandoff()
            defer { inputInbox?.endInputHandoff() }
            inputAttemptChanged?(true)
            let turnID = try await controller.sendUserMessage(providerBoundText, delivery: delivery)
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                return .superseded
            }
            // Registering this turn lets a steer stage its own handoff before the runner resumes.
            if handoff.isStaged(in: outboundText), handoff == session.pendingHandoff {
                hostCapabilities.didSendHandoff(session)
            }
            session.acceptClaudeHostTurn(turnID, supersedes: delivery == .standard)
            return .sent
        } catch {
            if Self.wroteNothing(error) {
                inputAttemptChanged?(false)
            }
            guard intentIsCurrent(intent, for: session),
                  sessionOwnsClaudeController(controller, for: session)
            else {
                if !sessionOwnsClaudeController(controller, for: session) {
                    await controller.shutdown()
                }
                return .superseded
            }
            return recordSendFailure(
                "Claude native send failed: \(error.localizedDescription)",
                session: session,
                intent: intent,
                isSteer: isSteer
            )
        }
    }

    /// The controller refused the input before writing anything.
    private static func wroteNothing(_ error: Error) -> Bool {
        switch error as? NativeAgentRuntimeControllerError {
        case .cancelledBeforeWrite, .processNotRunning, .steeringDuringReplyUnsupported:
            true
        default:
            false
        }
    }

    /// Provider turns the listener has seen by the time this input is sent started before it and
    /// can't answer it. Their completions, buffered or still to come, neither end the attempt nor
    /// set its outcome.
    private func protectProviderTurnsPrecedingInput(
        _ inbox: ClaudeAttemptEventSubscription,
        session: AgentTabSession
    ) {
        let liveTurnIDs = controllerListeners[session.tabID]?.providerTurnIDs ?? []
        let predecessorTurnIDs = liveTurnIDs
            .union(inbox.bufferedProviderTurnIDs)
            .subtracting(session.claudeExpectedTurnIDs)
        guard !predecessorTurnIDs.isEmpty else { return }
        session.claudeExpectedTurnIDs.formUnion(predecessorTurnIDs)
        session.claudeSupersedingProtectedTurnIDs.formUnion(predecessorTurnIDs)
        session.pendingSupersedingTurnCompletions += predecessorTurnIDs.count
    }

    /// Ends a send that failed with `message`. A steer's failure adds no error row, because the
    /// flush that sent the steer adds one worded for its sender.
    private func recordSendFailure(
        _ message: String,
        session: AgentTabSession,
        intent: NativeSessionIntent,
        isSteer: Bool
    ) -> NativeSendOutcome {
        guard intentIsCurrent(intent, for: session) else { return .superseded }
        guard !isSteer else { return .failed(message: message) }
        if session.items.last?.kind != .error || session.items.last?.text != message {
            session.appendItem(
                AgentChatItem.error(
                    message,
                    sequenceIndex: session.nextSequenceIndex
                )
            )
        }
        session.isDirty = true
        hostCapabilities.requestUIRefresh(session, true)
        hostCapabilities.scheduleSave(session)
        return .failed(message: message)
    }

    private func interruptClaudeTurnIfNeeded(
        session: AgentTabSession,
        controller: any NativeAgentRuntimeControlling,
        handler: ClaudeAgentToolTrackingHandler
    ) async -> Bool {
        let hadTurnInFlight = await controller.hasTurnInFlight
        guard hadTurnInFlight else { return true }

        if let runID = session.runID {
            switch await awaitSteeringInterruptSafePoint(
                session: session,
                runID: runID,
                handler: handler
            ) {
            case .ready:
                break
            case let .timedOut(_, _, stillActive) where !stillActive:
                // Local MCP execution is already idle; a lagging provider ACK should not
                // bounce the queued steer if Claude accepts the native interrupt/resend.
                break
            case .cancelled, .timedOut:
                return false
            }
        }

        // An unanswered permission request would hold the interrupted turn, so it's cancelled
        // first, and the session stops showing it.
        let permissionIDs = openClaudePermissionIDs(for: session)
        if let approval = session.pendingApproval, case let .claudeControl(requestID) = approval.requestID {
            _ = session.dismissClaudeApproval(requestID: requestID)
            hostCapabilities.requestUIRefresh(session, true)
        }
        let listener = controllerListeners[session.tabID]
        for id in permissionIDs {
            listener?.withdrawApproval(id)
            await controller.respondToPermissionRequest(id: id, decision: .cancel)
            guard sessionOwnsClaudeController(controller, for: session) else { return false }
        }

        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        switch interruptOutcome {
        case .acknowledged, .noTurnInFlight:
            return true
        case .timedOut, .failed:
            // Race tolerance: the active turn may have naturally completed after our
            // initial hasTurnInFlight check but before the interrupt was acknowledged.
            // Re-check and only proceed if the turn has already ended.
            let stillInFlight = await controller.hasTurnInFlight
            return !stillInFlight
        }
    }

    func submitApprovalDecision(
        session: AgentTabSession,
        decision: AgentApprovalDecision
    ) {
        guard let request = session.pendingApproval,
              let controller = session.claudeController,
              case let .claudeControl(requestID) = request.requestID
        else {
            return
        }
        session.pendingApproval = nil
        controllerListeners[session.tabID]?.approvalAnswered(requestID)
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus("Thinking…", source: .transport)
        session.runState = .running
        hostCapabilities.requestUIRefresh(session, true)
        Task { [controller] in
            await controller.respondToPermissionRequest(id: requestID, decision: decision)
        }
    }

    /// Detaches the current Claude controller and its tool tracker synchronously
    /// so a replacement run cannot be affected by the old controller's async cleanup.
    func prepareClaudeCancelSync(_ session: AgentTabSession) -> DetachedClaudeController? {
        guard session.selectedAgent.usesClaudeNativeRuntime else { return nil }
        invalidateControllerRetirement(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        // Force reset: user cancel / provider identity transition — no run
        // survives, and this synchronous path decides that authoritatively.
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        return detached
    }

    private func prepareClaudeProviderIdentityResetSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        let detached = prepareClaudeCancelSync(session)
        invalidatePendingClaudeResumeTransfer(for: session)
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        return detached
    }

    func handleProviderIdentityTransitionSync(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    func handleProviderIdentityTransition(
        session: AgentTabSession,
        from previousAgent: AgentProviderKind,
        to nextAgent: AgentProviderKind
    ) async {
        guard previousAgent.usesClaudeNativeRuntime,
              !nextAgent.usesClaudeNativeRuntime || previousAgent != nextAgent
        else {
            return
        }
        let detached = prepareClaudeProviderIdentityResetSync(session)
        await cancelClaudeRun(session, oldController: detached)
    }

    func prepareForConversationResetSync(_ session: AgentTabSession) {
        let detached = prepareClaudeCancelSync(session)
        invalidatePendingClaudeResumeTransfer(for: session)
        Task { await cancelClaudeRun(session, oldController: detached) }
    }

    /// Returns the transfer that shuts `oldController` down, with its generation when it was
    /// installed as the tab's pending transfer. A transfer for the tab's earlier chat or one that
    /// would replace a pending transfer only shuts the process down. It has no generation.
    @discardableResult
    func beginClaudeResumeTransferIfNeeded(
        for session: AgentTabSession,
        oldController: DetachedClaudeController?
    ) -> (task: Task<NativeAgentRuntimeSessionRef, Never>, generation: UUID?)? {
        guard let oldController else { return nil }
        let task = Task { @MainActor [self, session] in
            await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
        }
        guard oldController.binding == session.persistentSessionBindingIdentity,
              pendingResumeTransferTasksByTabID[session.tabID] == nil
        else {
            retiredResumeTransferTasksByTabID[session.tabID, default: []].append(task)
            return (task, nil)
        }
        let generation = UUID()
        pendingResumeTransferGenerationByTabID[session.tabID] = generation
        pendingResumeTransferTasksByTabID[session.tabID] = task
        return (task, generation)
    }

    func awaitPendingClaudeResumeTransferIfNeeded(
        for session: AgentTabSession
    ) async {
        while let task = retiredResumeTransferTasksByTabID[session.tabID]?.first {
            _ = await task.value
            retiredResumeTransferTasksByTabID[session.tabID]?.removeAll { $0 == task }
        }
        retiredResumeTransferTasksByTabID[session.tabID] = nil

        guard let task = pendingResumeTransferTasksByTabID[session.tabID],
              let generation = pendingResumeTransferGenerationByTabID[session.tabID]
        else {
            return
        }
        await finishPendingClaudeResumeTransfer(task, generation: generation, for: session)
    }

    /// Awaits `transfer`, then clears it and installs the provider session ID it captured, but
    /// only while `generation` is still the tab's pending transfer.
    private func finishPendingClaudeResumeTransfer(
        _ transfer: Task<NativeAgentRuntimeSessionRef, Never>,
        generation: UUID,
        for session: AgentTabSession
    ) async {
        let sessionRef = await transfer.value
        guard pendingResumeTransferGenerationByTabID[session.tabID] == generation else { return }
        pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
        updateProviderSessionIDIfNeeded(
            sessionRef.sessionID,
            for: session
        )
    }

    func hasPendingResumeTransfer(
        for session: AgentTabSession
    ) -> Bool {
        pendingResumeTransferTasksByTabID[session.tabID] != nil
            || retiredResumeTransferTasksByTabID[session.tabID]?.isEmpty == false
    }

    func invalidatePendingClaudeResumeTransfer(
        for session: AgentTabSession
    ) {
        if let task = pendingResumeTransferTasksByTabID[session.tabID] {
            retiredResumeTransferTasksByTabID[session.tabID, default: []].append(task)
        }
        pendingResumeTransferTasksByTabID.removeValue(forKey: session.tabID)
        pendingResumeTransferGenerationByTabID.removeValue(forKey: session.tabID)
    }

    /// Async cleanup for a synchronously detached controller after cancel.
    func cancelClaudeRun(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController?
    ) async {
        guard let oldController else { return }
        _ = await cancelClaudeRunAndCaptureSessionRef(session, oldController: oldController)
    }

    private func cancelClaudeRunAndCaptureSessionRef(
        _ session: AgentTabSession,
        oldController: DetachedClaudeController
    ) async -> NativeAgentRuntimeSessionRef {
        let controller = oldController.controller
        // A late answer from the UI can't reach this process once it's detached, so its open
        // permission requests are denied before the interrupt.
        for id in oldController.pendingPermissionIDs {
            await controller.respondToPermissionRequest(id: id, decision: .cancel)
        }
        let interruptOutcome = await controller.interruptTurn(reason: "interrupt")
        await stopToolTracking(oldController, for: session)
        if interruptOutcome == .acknowledged {
            // Give Claude ~200 ms to persist any in-flight state before we
            // tear down the process. The UI doesn't block on this — the
            // controller was already detached by prepareClaudeCancelSync.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let sessionRef = await controller.currentSessionRef()
        await controller.shutdown()
        return sessionRef
    }

    func shutdownClaudeSessionIfNeeded(_ session: AgentTabSession) async {
        guard session.claudeController != nil
            || hasPendingResumeTransfer(for: session)
            || session.selectedAgent.usesClaudeNativeRuntime
        else {
            return
        }
        await shutdownClaudeSession(session)
    }

    /// Tab/context-terminal shutdown with force semantics: every caller is
    /// tab-terminal (window/tab close, session delete, execution-location
    /// change), so any run present — including one that started during the
    /// awaits below — must not survive. Workspace-switch discard does not use
    /// this path; it transfers ownership synchronously via
    /// `detachForWorkspaceSwitchFinalizeSync` and retires the handle in the
    /// background.
    func shutdownClaudeSession(_ session: AgentTabSession) async {
        await awaitPendingClaudeResumeTransferIfNeeded(for: session)
        if let controller = session.claudeController {
            guard let detached = detachClaudeController(
                controller,
                from: session,
                removeToolTracking: true,
                preservingAttemptEvents: false
            ), await retireClaudeController(
                detached,
                for: session,
                captureProviderSessionID: true
            ) else {
                return
            }
        } else {
            invalidateControllerRetirement(for: session)
            clearClaudeControllerLaunchMetadata(for: session)
        }
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        await clearClaudeToolTracking(for: session)
    }

    /// Synchronous half of workspace-switch discard: transfers ownership of the
    /// session's Claude runtime (controller + tool tracker) into a detached
    /// handle and clears the coordinator's tab-scoped metadata for the tab.
    /// Runs on the main actor with no suspension, after all cancellation awaits
    /// and before the session map is cleared, so the captured handle is provably
    /// the discarded session's own. The caller retires the handle with
    /// `retireDetachedControllerForWorkspaceSwitch`.
    func detachForWorkspaceSwitchFinalizeSync(
        _ session: AgentTabSession
    ) -> DetachedClaudeController? {
        invalidateControllerRetirement(for: session)
        invalidatePendingClaudeResumeTransfer(for: session)
        let detached = session.claudeController.flatMap {
            detachClaudeController($0, from: session, removeToolTracking: true, preservingAttemptEvents: false)
        }
        if detached == nil {
            clearClaudeControllerLaunchMetadata(for: session)
        }
        session.pendingSupersedingTurnCompletions = 0
        session.claudeSupersedingProtectedTurnIDs.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        return detached
    }

    /// Background half of workspace-switch discard: retires a handle captured by
    /// `detachForWorkspaceSwitchFinalizeSync`. Instance-scoped only — reads no
    /// live session state and touches no tab-keyed coordinator registries, so a
    /// same-tab successor can never be affected. `discardedSession` is the
    /// discarded session object the tool tracker was correlated with; it is no
    /// longer reachable from the session map.
    func retireDetachedControllerForWorkspaceSwitch(
        _ detached: DetachedClaudeController,
        discardedSession session: AgentTabSession
    ) async {
        await detached.controller.shutdown()
        await stopToolTracking(detached, for: session)
    }

    private func clearClaudeToolTracking(
        for session: AgentTabSession
    ) async {
        guard let handler = toolHandlerByTabID.removeValue(forKey: session.tabID) else { return }
        await handler.stopTracking(for: session)
    }

    // MARK: - Tool Tracking Delegation

    /// Forwarding wrapper for callers that still reference the coordinator for provider tool calls.
    func handleClaudeProviderRepoPromptToolCall(
        invocationID: UUID?,
        toolName: String,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleClaudeProviderRepoPromptToolCall(
            invocationID: invocationID,
            toolName: toolName,
            argsJSON: argsJSON,
            session: session
        )
    }

    /// Forwarding wrapper for callers that still reference the coordinator for suppression checks.
    func shouldSuppressClaudeProviderToolResult(
        toolName: String,
        argsJSON: String?,
        outputJSON: String,
        invocationID: UUID?,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).shouldSuppressClaudeProviderToolResult(
            toolName: toolName,
            argsJSON: argsJSON,
            outputJSON: outputJSON,
            invocationID: invocationID,
            session: session
        )
    }

    // MARK: - Tool Tracking Public API

    /// Reset turn-scoped correlation state for the given session.
    func resetToolCorrelation(for session: AgentTabSession) {
        toolHandler(for: session).resetTurnState(for: session)
    }

    /// Forward a tracker tool call to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolCall(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolCall(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            session: session
        )
    }

    /// Forward a tracker tool result to the per-tab handler (used by tests and internal paths).
    func handleClaudeTrackerToolResult(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        toolHandler(for: session).handleTrackerToolResult(
            invocationID: invocationID,
            toolName: toolName,
            args: args,
            resultJSON: resultJSON,
            isError: isError,
            session: session
        )
    }

    // MARK: - Provider Stream Tool Event Handling

    /// Handle tool events from the Claude provider stream.
    /// Returns `true` when the event was consumed or suppressed.
    @discardableResult
    func handleToolStreamEvent(
        _ event: AgentToolStreamEvent,
        session: AgentTabSession
    ) -> Bool {
        toolHandler(for: session).handleProviderToolEvent(event, session: session)
    }

    private func effectiveClaudeRuntimePermission(
        for session: AgentTabSession
    ) -> ClaudeControllerLaunchPolicy {
        guard let providerBindingService else {
            return ClaudeControllerLaunchPolicy(
                permissionMode: session.permissionProfile.claudePermissionMode,
                allowNativeBashTool: session.permissionProfile == .mcpSafeDefaults ? false : nil,
                mcpStrictMode: session.permissionProfile == .mcpSafeDefaults ? true : nil
            )
        }
        let permissionMode = providerBindingService.runtimePermission(
            for: session.selectedAgent,
            profile: session.permissionProfile
        ).claudePermissionMode
        let preferences = providerBindingService.preferences
        return ClaudeControllerLaunchPolicy.resolve(
            permissionMode: permissionMode,
            profile: session.permissionProfile,
            defaults: preferences.defaults,
            securePermissions: preferences.securePermissions
        )
    }

    private func unsupportedAutoFallback(
        for session: AgentTabSession
    ) -> ClaudeAgentToolPreferences.UnsupportedAutoPermissionFallback {
        session.parentSessionID == nil ? .autoApproveEdits : .fullAccess
    }

    private func effectiveClaudePermissionResolution(
        for session: AgentTabSession,
        selectedModelRaw: String,
        runtimePermission: ClaudeControllerLaunchPolicy? = nil
    ) -> ClaudeAgentToolPreferences.PermissionModeResolution {
        ClaudeAgentToolPreferences.resolvePermissionMode(
            requestedMode: (runtimePermission ?? effectiveClaudeRuntimePermission(for: session)).permissionMode
                ?? session.permissionProfile.claudePermissionMode,
            agentKind: session.selectedAgent,
            selectedModelRaw: selectedModelRaw,
            unsupportedAutoFallback: unsupportedAutoFallback(for: session)
        )
    }

    private func effectiveClaudeModel(for session: AgentTabSession) -> String? {
        effectiveClaudeModel(selectedModelRaw: session.selectedModelRaw)
    }

    private func effectiveClaudeModel(selectedModelRaw: String) -> String? {
        let selectedRaw = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedRaw.isEmpty, selectedRaw != AgentModel.defaultModel.rawValue else {
            return nil
        }
        return selectedRaw
    }

    private func currentClaudeEffortLevel(for session: AgentTabSession) -> ClaudeCodeEffortLevel {
        providerBindingService?.claudeEffortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        ) ?? ClaudeAgentToolPreferences.effortLevel(
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
    }

    private func agentModeInstructionInjection(for session: AgentTabSession) -> String {
        SystemPromptService.agentModePrompt(
            agentKind: session.selectedAgent,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            codeMapsDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
    }

    private func agentModeSystemPromptOverride(for session: AgentTabSession) -> String? {
        ClaudeAgentToolPreferences.agentModePromptDelivery().nativeSystemPromptOverride(
            instructions: agentModeInstructionInjection(for: session)
        )
    }

    private func providerBoundUserMessage(_ outboundText: String, instructions: String) -> String {
        ClaudeCompatiblePluginBridge.providerBoundUserMessage(
            outboundText,
            instructions: instructions,
            delivery: ClaudeAgentToolPreferences.agentModePromptDelivery()
        )
    }
}
