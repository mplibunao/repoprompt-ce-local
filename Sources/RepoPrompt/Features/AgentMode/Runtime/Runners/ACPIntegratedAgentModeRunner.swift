import Foundation
import MCP

@MainActor
final class ACPIntegratedAgentModeRunner {
    private enum TransientOperationResult {
        case completed
        case cancelled
        case failed(errorText: String?)
        case superseded

        var debugDescription: String {
            switch self {
            case .completed:
                "state=completed error=nil"
            case .cancelled:
                "state=cancelled error=nil"
            case let .failed(errorText):
                "state=failed error=\(errorText ?? "nil")"
            case .superseded:
                "state=superseded error=nil"
            }
        }
    }

    private struct TransientExecutionClassification {
        let report: DomainAgentRunExecutionReport
        let errorText: String?
    }

    private struct ExplicitTerminalFailure: Error {
        let errorText: String?
    }

    /// A detached controller's shutdown. Only the task holding the controller shuts it down, so a
    /// waiter never mistakes a controller that is already closing for one that has exited.
    private struct ControllerRetirement {
        let generation: UUID
        let task: Task<Void, Never>
    }

    /// What the idle timer needs from the view model, which owns the session map and the shared
    /// retirement operation.
    struct IdleRetirementHost {
        /// The idle-shutdown setting in whole minutes, read when the timer is armed and at each
        /// deadline.
        let shutdownMinutes: () -> Int
        let clock: AgentProviderIdleClock
        let isSessionCurrent: @MainActor (_ session: AgentTabSession) -> Bool
        /// `AgentModeViewModel.retireProviderIfIdle`.
        let retireIfIdle: @MainActor (
            _ session: AgentTabSession,
            _ reason: AgentProviderRetirementReason,
            _ expectedControllerID: ObjectIdentifier,
            _ isRequestCurrent: @MainActor () -> Bool
        ) async -> AgentProviderRetirementResult
    }

    private typealias IdleTimerArm = AgentProviderIdleTimerArm
    typealias IdleTimerOutcome = AgentProviderIdleTimerOutcome

    private let hooks: AgentModeRunService.Hooks
    private let terminalCommitBarrier: AgentRunTerminalCommitBarrier
    private let toolTrackingHooks: AgentToolTrackingHooks
    private let providerFactory: AgentModeViewModel.ACPProviderFactory
    private let controllerFactory: AgentModeViewModel.ACPControllerFactory
    private let followUpRespawnAdmissions = ACPFollowUpRespawnAdmissions()
    private var toolTrackingByTabID: [UUID: AgentToolTrackingController] = [:]
    private var toolTrackingRunIDByTabID: [UUID: UUID] = [:]
    private var acpProviderInvocationByTrackerInvocationIDByTabID: [UUID: [UUID: UUID]] = [:]
    private var acpProviderPlaceholderInvocationIDsByTabID: [UUID: Set<UUID>] = [:]
    private var retirementByTabID: [UUID: ControllerRetirement] = [:]
    private let idleRetirement: IdleRetirementHost
    private let idleTimers = PerKeyTaskStore<UUID>()
    /// The process run, per tab, whose agent the idle timer last kept because it can't reload a
    /// saved conversation, so that decision is logged once per agent process.
    private var resumeUnsupportedLoggedRunIDByTabID: [UUID: UUID] = [:]
    #if DEBUG
        /// Awaited by a retirement task before it shuts its controller down.
        var test_retirementWillShutDown: (@MainActor (_ tabID: UUID) async -> Void)?
        /// Called when a start finds the tab's retirement still running, before it waits for it.
        var test_startWillAwaitRetirement: (@MainActor (_ tabID: UUID) -> Void)?
        /// Called with each idle-timer deadline's decision. Tests wait on it instead of on time.
        var test_idleTimerOutcomeObserver: (@MainActor (_ tabID: UUID, _ outcome: IdleTimerOutcome) -> Void)?
    #endif

    private func log(_ message: String, runID: UUID) {
        guard AgentRuntimeProviderService.enableDebugLogging else { return }
        print("[ACP-Runner] run=\(runID) \(message)")
    }

    private func displayText(for error: Error) -> String {
        Self.displayText(for: error)
    }

    /// Shown when the agent couldn't load the session's stored conversation and a new one was
    /// opened. It doesn't say the transcript handoff arrived: the handoff goes with the message being
    /// sent and stays staged if that send fails.
    static func resumeFallbackNotice(for agentKind: AgentProviderKind) -> String {
        "\(agentKind.displayName) couldn't resume the previous conversation and started a new one. The new conversation doesn't have this transcript's full history or tool output."
    }

    private static func displayText(for error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case .missingOllamaURL:
                return "Missing Ollama URL."
            case .missingAzureConfiguration:
                return "Missing Azure OpenAI configuration."
            case .missingAPIKey:
                return "Missing API key."
            case .missingURL:
                return "Missing provider URL."
            case .providerNotConfigured:
                return "Provider is not configured."
            case .invalidModel:
                return "Invalid model."
            case .invalidSystemPrompt:
                return "Invalid system prompt."
            case .messageCreationFailed:
                return "Failed to create provider message."
            case let .invalidResponse(detail), let .invalidConfiguration(detail):
                return detail
            case let .apiError(source), let .unknown(source):
                return source.map(displayText) ?? String(describing: providerError)
            }
        }
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty
        {
            return description
        }
        let nsError = error as NSError
        if nsError.domain != NSCocoaErrorDomain || nsError.code != 0 {
            let description = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !description.isEmpty, description != "The operation couldn’t be completed." {
                return description
            }
        }
        return String(describing: error)
    }

    private static func executeTransientOperation(
        _ operation: () async throws -> TransientOperationResult
    ) async -> TransientExecutionClassification {
        var explicitFailureText: String??
        let report = await DomainAgentRunExecutionCore.execute(
            failureText: { error in
                if let failure = error as? ExplicitTerminalFailure {
                    return failure.errorText ?? ""
                }
                return displayText(for: error)
            }
        ) {
            switch try await operation() {
            case .completed:
                .completed(assistantText: nil)
            case .cancelled:
                throw CancellationError()
            case let .failed(errorText):
                explicitFailureText = .some(errorText)
                throw ExplicitTerminalFailure(errorText: errorText)
            case .superseded:
                .superseded
            }
        }

        let errorText: String? = if case let .some(explicitText) = explicitFailureText {
            explicitText
        } else if case let .terminal(outcome) = report.result, outcome.kind == .failed {
            outcome.assistantText
        } else {
            nil
        }
        return TransientExecutionClassification(report: report, errorText: errorText)
    }

    init(
        hooks: AgentModeRunService.Hooks,
        terminalCommitBarrier: AgentRunTerminalCommitBarrier,
        toolTrackingHooks: AgentToolTrackingHooks,
        providerFactory: @escaping AgentModeViewModel.ACPProviderFactory,
        controllerFactory: @escaping AgentModeViewModel.ACPControllerFactory,
        idleRetirement: IdleRetirementHost
    ) {
        self.hooks = hooks
        self.terminalCommitBarrier = terminalCommitBarrier
        self.toolTrackingHooks = toolTrackingHooks
        self.providerFactory = providerFactory
        self.controllerFactory = controllerFactory
        self.idleRetirement = idleRetirement
    }

    func startRun(
        tabID: UUID,
        session: AgentTabSession,
        initialUserMessage: String,
        initialMessageForRun: String,
        attachments: [AgentImageAttachment],
        runRequest: ACPRunRequest,
        submissionID: UUID?,
        makeLease: @escaping (_ runID: UUID) -> MCPBootstrapLease
    ) async {
        guard let agentKind = runRequest.agentKind else {
            log("start rejected: the request names no agent", runID: session.runID ?? UUID())
            assertionFailure("An Agent Mode run needs a request that names its agent.")
            return
        }
        let attachmentReservationID = hooks.attachments.reserveAttachmentsForTurn(attachments, session)

        if initialMessageForRun != initialUserMessage, let submissionID {
            session.replaceQueuedUserInputTokenEstimate(
                forSubmission: submissionID,
                tokens: hooks.usage.estimateRuntimeTokens(initialMessageForRun)
            )
        }
        hooks.usage.startNonCodexTurnAccountingIfNeeded(session, initialMessageForRun, submissionID)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()

        let ownership = session.beginRunAttempt(source: "acp")
        let runAttemptID = ownership.attemptID
        session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .preparingRuntime)
        session.runState = .running
        hooks.presentation.setAgentRunActive(session, true)
        setRunningStatus(initialTransportStatusText(for: agentKind), source: .transport, session: session, urgent: true)

        let freshRunRequest = runRequest
        // No idle deadline falls inside a run. Its terminal arms a new timer if it keeps the controller.
        if idleRetirement.isSessionCurrent(session) {
            idleTimers.cancel(tabID)
        }
        // A retired process exits before the next one starts. The run state set above blocks any new
        // retirement, and the request built before this call stays valid because retirement never
        // changes the stored conversation ID.
        while let retirement = retirementByTabID[tabID] {
            #if DEBUG
                test_startWillAwaitRetirement?(tabID)
            #endif
            await retirement.task.value
        }
        guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID) else { return }
        if let existingController = session.acpController {
            let isCompatible = await existingController.isCompatibleWith(request: runRequest)
            guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID) else { return }
            let hasReusableSession = isCompatible ? await existingController.hasReusableSession : false
            guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID) else { return }
            if isCompatible,
               hasReusableSession,
               let runID = AgentModeProcessRunIdentity.existingProcessRunID(for: session)
            {
                guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else { return }
                let deferredLease = agentKind.requiresPrePromptAgentModeMCPRouting
                    ? nil
                    : makeLease(runID)
                let respawnAdmission = followUpRespawnAdmissions.make(
                    agentKind: agentKind,
                    runID: runID,
                    makeLease: makeLease
                )
                session.installRunAttemptTerminalResources(ownership: ownership) { [weak self] terminalState in
                    let trackerTeardown = self?.prepareToolTrackingTeardown(for: session, matchingRunID: runID)
                    return {
                        await trackerTeardown?()
                        switch terminalState {
                        case .failed:
                            await deferredLease?.failAndCleanup()
                        case .cancelled:
                            await deferredLease?.cancelAndCleanup()
                        case .completed:
                            await deferredLease?.cleanupDeferredRouting()
                        default:
                            break
                        }
                        await respawnAdmission?.settle(terminalState)
                    }
                }
                session.agentTask = Task { [weak self, weak session] in
                    guard let self, let session else { return }
                    if let clientNameHint = agentKind.mcpClientNameHint {
                        await startToolTracking(for: session, runID: runID, clientNameHint: clientNameHint)
                    }
                    await withTaskCancellationHandler {
                        await self.continueRun(
                            tabID: tabID,
                            session: session,
                            runID: runID,
                            runAttemptID: runAttemptID,
                            initialMessageForRun: initialMessageForRun,
                            attachments: attachments,
                            controller: existingController,
                            agentKind: agentKind,
                            runRequest: runRequest,
                            deferredLease: deferredLease,
                            respawnAdmission: respawnAdmission,
                            attachmentReservationID: attachmentReservationID
                        )
                    } onCancel: {}
                }
                return
            }

            session.acpController = nil
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            await existingController.shutdown()
            guard isStartupStillCurrent(session: session, runAttemptID: runAttemptID) else { return }
        }
        let runID = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        let lease = makeLease(runID)
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else { return }

        let provider: any ACPAgentProvider
        do {
            guard let created = try await providerFactory(agentKind, runRequest.modelString) else {
                await failBeforeProviderSend(
                    tabID: tabID,
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    attachmentReservationID: attachmentReservationID,
                    errorText: "No ACP provider is registered for \(agentKind.displayName)."
                )
                return
            }
            provider = created
        } catch {
            await failBeforeProviderSend(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: "ACP provider construction failed: \(error.localizedDescription)"
            )
            return
        }
        let support: ACPSupportResult
        do {
            support = try await provider.support(for: freshRunRequest)
        } catch is CancellationError {
            await cancelBeforeProviderSend(
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID
            )
            return
        } catch {
            await failBeforeProviderSend(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: "ACP support preflight failed: \(error.localizedDescription)"
            )
            return
        }
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) else { return }
        guard support == .supported else {
            await failBeforeProviderSend(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: support.reason ?? "\(agentKind.displayName) ACP is not available."
            )
            return
        }
        let controller: ACPAgentSessionController
        do {
            controller = try controllerFactory(provider, freshRunRequest)
        } catch {
            await failBeforeProviderSend(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                attachmentReservationID: attachmentReservationID,
                errorText: "ACP controller init failed: \(error.localizedDescription)"
            )
            return
        }

        await controller.setExpectedMCPRunID(runID)
        session.acpController = controller
        let requiresPrePromptMCPRouting = agentKind.requiresPrePromptAgentModeMCPRouting
        session.installRunAttemptTerminalResources(ownership: ownership) { [weak self] terminalState in
            let trackerTeardown = self?.prepareToolTrackingTeardown(for: session, matchingRunID: runID)
            return {
                await trackerTeardown?()
                switch terminalState {
                case .failed:
                    if requiresPrePromptMCPRouting {
                        await lease.failAndRelease()
                    } else {
                        await lease.failAndCleanup()
                    }
                case .cancelled:
                    await lease.cancelAndCleanup()
                case .completed:
                    if !requiresPrePromptMCPRouting {
                        await lease.cleanupDeferredRouting()
                    }
                default:
                    break
                }
            }
        }
        session.agentTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            if let clientNameHint = agentKind.mcpClientNameHint {
                await startToolTracking(for: session, runID: runID, clientNameHint: clientNameHint)
            }
            await withTaskCancellationHandler {
                await self.startFreshRun(
                    tabID: tabID,
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    initialMessageForRun: initialMessageForRun,
                    attachments: attachments,
                    controller: controller,
                    agentKind: agentKind,
                    runRequest: freshRunRequest,
                    lease: lease,
                    attachmentReservationID: attachmentReservationID
                )
            } onCancel: {}
        }
    }

    /// Detaches `expectedController` and registers its shutdown in one main-actor slice. The next
    /// start on the tab waits for that shutdown and opens a new controller that loads the stored
    /// conversation. Returns nil when `expectedController` is no longer the session's controller.
    func beginRetirement(
        for session: AgentTabSession,
        expectedController: ACPAgentSessionController
    ) -> Task<Void, Never>? {
        guard let controller = session.acpController, controller === expectedController else { return nil }
        let tabID = session.tabID
        let runID = session.runID
        let trackerTeardown = prepareToolTrackingTeardown(for: session, matchingRunID: runID)
        session.acpController = nil
        if let runID {
            session.clearRunID(ifCurrent: runID)
        }
        let previous = retirementByTabID[tabID]?.task
        let generation = UUID()
        #if DEBUG
            let willShutDown = test_retirementWillShutDown
        #endif
        let task = Task { @MainActor [weak self] in
            await previous?.value
            #if DEBUG
                await willShutDown?(tabID)
            #endif
            await controller.shutdown()
            await trackerTeardown?()
            guard let self, retirementByTabID[tabID]?.generation == generation else { return }
            retirementByTabID.removeValue(forKey: tabID)
        }
        retirementByTabID[tabID] = ControllerRetirement(generation: generation, task: task)
        return task
    }

    /// The tab's latest controller retirement still running. It waits for the tab's earlier ones.
    func pendingRetirementTask(for tabID: UUID) -> Task<Void, Never>? {
        retirementByTabID[tabID]?.task
    }

    /// Returns whether the agent has the message, also when its turn failed or was stopped.
    func submitActivePrompt(
        session: AgentTabSession,
        messageForRun: String,
        attachments: [AgentImageAttachment],
        runRequest: ACPRunRequest,
        targetRunID: UUID?,
        targetRunAttemptID: UUID?,
        targetController: ACPAgentSessionController,
        takeSteers: @MainActor () -> Bool
    ) async -> Bool {
        guard runRequest.agentKind == session.selectedAgent,
              runRequest.agentKind?.acpProviderID != nil,
              session.runState == .running,
              let controller = session.acpController,
              controller === targetController,
              let runID = session.runID,
              runID == targetRunID,
              let runAttemptID = session.activeRunAttemptID,
              runAttemptID == targetRunAttemptID
        else {
            let diagnosticRunID = session.runID ?? targetRunID ?? UUID()
            log("active prompt preflight rejected selected=\(session.selectedAgent.rawValue) request=\(runRequest.agentKind?.rawValue ?? "none") state=\(session.runState.rawValue) runID=\(String(describing: session.runID)) targetRunID=\(String(describing: targetRunID)) attempt=\(String(describing: session.activeRunAttemptID)) targetAttempt=\(String(describing: targetRunAttemptID)) hasController=\(session.acpController != nil) controllerMatches=\(session.acpController === targetController)", runID: diagnosticRunID)
            return false
        }
        guard await controller.isCompatibleWith(request: runRequest) else {
            log("active prompt preflight rejected incompatible ACP request model=\(runRequest.modelString ?? "default") workspace=\(runRequest.workspacePath ?? "nil")", runID: runID)
            return false
        }
        guard session.runState == .running,
              session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              session.acpController === controller
        else {
            log("active prompt preflight became stale after compatibility check state=\(session.runState.rawValue) runID=\(String(describing: session.runID)) attempt=\(String(describing: session.activeRunAttemptID))", runID: runID)
            return false
        }

        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
        // Active steering must not reconfigure ACP session mode/model. Agent-mode UI
        // locks provider selection while a run is active, and reapplying Cursor/OpenCode
        // dynamic model aliases (notably Cursor `auto`) can fail before session/cancel.

        setRunningStatus("Interrupting…", source: .transport, session: session, urgent: true)
        log("active steering interrupt begin attempt=\(runAttemptID)", runID: runID)
        do {
            try await controller.interruptActivePromptForSteering()
            log("active steering interrupt settled attempt=\(runAttemptID)", runID: runID)
        } catch {
            let normalized = await controller.normalizeError(error)
            let normalizedText = displayText(for: normalized)
            log("active steering interrupt failed attempt=\(runAttemptID) raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
            return false
        }

        guard session.runState == .running,
              session.runID == runID,
              session.activeRunAttemptID == runAttemptID,
              session.acpController === controller
        else {
            log("active steering became stale after interrupt state=\(session.runState.rawValue) currentRunID=\(String(describing: session.runID)) currentAttempt=\(String(describing: session.activeRunAttemptID))", runID: runID)
            return false
        }

        let agentMessage = hooks.providerInput.buildHeadlessAgentMessage(
            session,
            messageForRun,
            runID,
            attachments
        )

        guard takeSteers() else { return false }
        let binding = session.persistentSessionBindingIdentity
        do {
            log("active steering session/prompt begin attempt=\(runAttemptID)", runID: runID)
            try await controller.prompt(agentMessage, request: runRequest)
            log("active steering session/prompt completed attempt=\(runAttemptID)", runID: runID)
            let identity = await controller.currentProviderSessionIdentity()
            applyProviderSessionIdentity(identity, binding: binding, session: session)
            // A successful prompt return means the steering prompt was delivered and
            // completed at the ACP layer. The event consumer may already have handled
            // the terminal and finalized the run, so do not require the original
            // activeRunAttemptID to still be present here.
            return true
        } catch {
            let agentHasMessage = await controller.promptWasWritten
            let identity = await controller.refreshProviderSessionIdentityAfterPromptInterruption()
            applyProviderSessionIdentity(identity, binding: binding, session: session)
            let normalized = await controller.normalizeError(error)
            let normalizedText = displayText(for: normalized)
            log("active steering session/prompt failed attempt=\(runAttemptID) raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
            return agentHasMessage
        }
    }

    private func isStartupStillCurrent(
        session: AgentTabSession,
        runID: UUID? = nil,
        runAttemptID: UUID
    ) -> Bool {
        guard session.activeRunAttemptID == runAttemptID,
              session.runState.isActive
        else {
            return false
        }
        if let runID {
            return session.runID == runID
        }
        return true
    }

    private func failBeforeProviderSend(
        tabID _: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        attachmentReservationID: UUID?,
        errorText: String
    ) async {
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: .failed,
            source: "acp.startupFailure",
            errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: {
                session.acpController = nil
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                return nil
            }
        ))
    }

    private func cancelBeforeProviderSend(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        attachmentReservationID: UUID?
    ) async {
        guard isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID),
              let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: .cancelled,
            source: "acp.startupCancelled",
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: {
                session.acpController = nil
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                return nil
            }
        ))
    }

    private func startFreshRun(
        tabID: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        initialMessageForRun: String,
        attachments: [AgentImageAttachment],
        controller: ACPAgentSessionController,
        agentKind: AgentProviderKind,
        runRequest: ACPRunRequest,
        lease: MCPBootstrapLease,
        attachmentReservationID: UUID?
    ) async {
        let modelDescription = runRequest.modelString ?? "default"
        let resumeDescription = runRequest.resumeSessionID ?? "nil"
        let workspaceDescription = runRequest.workspacePath ?? "nil"
        log("fresh start begin model=\(modelDescription) resume=\(resumeDescription) workspace=\(workspaceDescription)", runID: runID)
        let acquired = await lease.acquire()
        guard acquired else {
            log("lease acquire failed", runID: runID)
            await handleAcquireFailure(
                tabID: tabID,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                controller: controller,
                lease: lease,
                attachmentReservationID: attachmentReservationID
            )
            return
        }

        var providerInitializationCompleted = false
        let classification = await Self.executeTransientOperation {
            do {
                let providerName = agentKind.rawValue
                await lease.providerInitializationStarted(provider: providerName)
                log("bootstrap begin", runID: runID)
                let bootstrap = try await controller.bootstrap()
                providerInitializationCompleted = true
                await lease.providerInitializationCompleted(provider: providerName, outcome: "ready")
                log("bootstrap completed sessionID=\(bootstrap.sessionID)", runID: runID)
                guard session.runID == runID,
                      session.activeRunAttemptID == runAttemptID
                else {
                    await controller.shutdown()
                    return .superseded
                }
                let binding = session.persistentSessionBindingIdentity
                var initialMessageForPromptTurn = initialMessageForRun
                if bootstrap.didFallbackToNewSessionAfterLoadFailure {
                    await hooks.providerInput.stageResumeRecoveryHandoffIfNeeded(session)
                    initialMessageForPromptTurn = hooks.providerInput.prependPendingHandoffIfNeeded(initialMessageForRun, session)
                    if isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID) {
                        session.appendItem(
                            AgentChatItem.system(
                                Self.resumeFallbackNotice(for: agentKind),
                                sequenceIndex: session.nextSequenceIndex
                            )
                        )
                    }
                }
                applyProviderSessionIdentity(
                    bootstrap.providerSessionIdentity,
                    invalidatedResumeSessionID: bootstrap.invalidatedResumeSessionID,
                    binding: binding,
                    session: session
                )
                _ = syncACPSelectedModelFromRegistryIfNeeded(agentKind: agentKind, session: session)
                session.isDirty = true
                hooks.persistence.scheduleSave(session)
                hooks.bindingObservation.updateBindings(session)

                guard try await configureControllerForRun(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    controller: controller,
                    agentKind: agentKind,
                    runRequest: runRequest
                ) else {
                    return .superseded
                }
                setRunningStatus(waitingForConnectionStatusText(for: agentKind), source: .transport, session: session, urgent: true)

                if agentKind.requiresPrePromptAgentModeMCPRouting {
                    let routed = await lease.releaseWhenRouted()
                    log("releaseWhenRouted routed=\(routed)", runID: runID)
                    guard routed else {
                        return .failed(
                            errorText: "RepoPrompt MCP routing did not complete before \(agentKind.displayName) ACP prompt submission."
                        )
                    }
                } else {
                    await lease.releaseGateForDeferredRouting()
                    log("deferred MCP routing until ACP prompt", runID: runID)
                }

                return await runPromptTurn(
                    session: session,
                    binding: binding,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    initialMessageForRun: initialMessageForPromptTurn,
                    attachments: attachments,
                    controller: controller,
                    agentKind: agentKind,
                    runRequest: runRequest,
                    attachmentReservationID: attachmentReservationID,
                    prepareControllerForNextTurn: false
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let normalized = await controller.normalizeError(error)
                let normalizedText = displayText(for: normalized)
                log("fresh start failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
                return .failed(errorText: normalizedText)
            }
        }

        if !providerInitializationCompleted,
           case let .terminal(outcome) = classification.report.result,
           outcome.kind == .cancelled || outcome.kind == .failed
        {
            await lease.providerInitializationCompleted(
                provider: agentKind.rawValue,
                outcome: outcome.kind == .cancelled ? "cancelled" : "failed"
            )
        }
        if case let .terminal(outcome) = classification.report.result, outcome.kind == .cancelled {
            log("fresh start cancelled", runID: runID)
        }
        await settleTransientExecution(
            classification,
            session: session,
            runID: runID,
            runAttemptID: runAttemptID,
            controller: controller,
            attachmentReservationID: attachmentReservationID
        )
    }

    private func continueRun(
        tabID _: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        initialMessageForRun: String,
        attachments: [AgentImageAttachment],
        controller: ACPAgentSessionController,
        agentKind: AgentProviderKind,
        runRequest: ACPRunRequest,
        deferredLease: MCPBootstrapLease?,
        respawnAdmission: ACPFollowUpRespawnAdmission?,
        attachmentReservationID: UUID?
    ) async {
        let classification = await Self.executeTransientOperation {
            do {
                guard await controller.hasReusableSession else {
                    return .failed(errorText: "\(agentKind.displayName) ACP session is no longer reusable.")
                }

                guard try await configureControllerForRun(
                    session: session,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    controller: controller,
                    agentKind: agentKind,
                    runRequest: runRequest
                ) else {
                    return .superseded
                }

                let binding = session.persistentSessionBindingIdentity
                if let deferredLease {
                    let acquired = await deferredLease.acquire()
                    guard acquired else {
                        return .failed(
                            errorText: "RepoPrompt MCP routing policy could not be prepared before \(agentKind.displayName) ACP prompt submission."
                        )
                    }
                    await deferredLease.releaseGateForDeferredRouting()
                    log("deferred MCP routing until ACP follow-up prompt", runID: runID)
                }
                if let respawnAdmission {
                    let armed = await respawnAdmission.arm()
                    try Task.checkCancellation()
                    log("follow-up MCP respawn admission armed=\(armed)", runID: runID)
                }

                return await runPromptTurn(
                    session: session,
                    binding: binding,
                    runID: runID,
                    runAttemptID: runAttemptID,
                    initialMessageForRun: initialMessageForRun,
                    attachments: attachments,
                    controller: controller,
                    agentKind: agentKind,
                    runRequest: runRequest,
                    attachmentReservationID: attachmentReservationID,
                    prepareControllerForNextTurn: true
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let normalized = await controller.normalizeError(error)
                let normalizedText = displayText(for: normalized)
                log("continue failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
                return .failed(errorText: normalizedText)
            }
        }

        await settleTransientExecution(
            classification,
            session: session,
            runID: runID,
            runAttemptID: runAttemptID,
            controller: controller,
            attachmentReservationID: attachmentReservationID
        )
    }

    private func runPromptTurn(
        session: AgentTabSession,
        binding: AgentPersistentSessionBindingIdentity?,
        runID: UUID,
        runAttemptID: UUID,
        initialMessageForRun: String,
        attachments: [AgentImageAttachment],
        controller: ACPAgentSessionController,
        agentKind: AgentProviderKind,
        runRequest: ACPRunRequest,
        attachmentReservationID: UUID?,
        prepareControllerForNextTurn: Bool
    ) async -> TransientOperationResult {
        log("prompt turn begin prepare=\(prepareControllerForNextTurn)", runID: runID)
        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
        let agentMessage = hooks.providerInput.buildHeadlessAgentMessage(
            session,
            initialMessageForRun,
            runID,
            attachments
        )
        hooks.providerInput.recordPendingHandoffSendOutcome(session, true)
        hooks.attachments.stageConsumedAttachmentFilesForDeferredCleanup(attachments, session)
        hooks.attachments.markAttachmentsConsumed(session, attachmentReservationID)

        if prepareControllerForNextTurn {
            let prepared = await controller.prepareForNextTurn()
            guard prepared else {
                return .failed(errorText: "\(agentKind.displayName) ACP session is no longer reusable.")
            }
        }
        let events = await controller.events
        let consumeTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session else {
                return TransientOperationResult.failed(errorText: "ACP event consumer deallocated.")
            }
            return await consumeEvents(
                events,
                session: session,
                runID: runID,
                runAttemptID: runAttemptID
            )
        }

        do {
            log("controller.prompt begin", runID: runID)
            try await controller.prompt(agentMessage, request: runRequest)
            let identity = await controller.currentProviderSessionIdentity()
            applyProviderSessionIdentity(identity, binding: binding, session: session)
            log("controller.prompt returned; awaiting event consumer", runID: runID)
        } catch {
            let identity = await controller.refreshProviderSessionIdentityAfterPromptInterruption()
            applyProviderSessionIdentity(identity, binding: binding, session: session)
            let normalizedError = await controller.normalizeError(error)
            let normalizedText = displayText(for: normalizedError)
            log("controller.prompt failed raw=\(String(describing: error)) normalized=\(normalizedText)", runID: runID)
            let outcome = await consumeTask.value
            return .failed(errorText: promptFailureErrorText(outcome: outcome, fallback: normalizedText))
        }

        let outcome = await consumeTask.value
        log("event consumer completed \(outcome.debugDescription)", runID: runID)
        return outcome
    }

    private func applyProviderSessionIdentity(
        _ identity: ACPProviderSessionIdentity,
        invalidatedResumeSessionID: String? = nil,
        binding: AgentPersistentSessionBindingIdentity?,
        session: AgentTabSession
    ) {
        guard binding == session.persistentSessionBindingIdentity else { return }
        let providerSessionID = identity.loadSessionID ?? identity.runtimeSessionID
        var changed = false
        let invalidated = invalidatedResumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let invalidated,
           !invalidated.isEmpty,
           session.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines) == invalidated,
           providerSessionID != invalidated
        {
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
            changed = true
        }
        if session.providerSessionID != providerSessionID {
            session.providerSessionID = providerSessionID
            session.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
                provider: session.selectedAgent.rawValue,
                explicit: nil,
                providerSessionID: providerSessionID,
                codexConversationID: session.codexConversationID,
                codexRolloutPath: session.codexRolloutPath
            )
            changed = true
        }
        guard changed else { return }
        session.isDirty = true
        hooks.persistence.scheduleSave(session)
        hooks.bindingObservation.updateBindings(session)
    }

    private func configureControllerForRun(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        agentKind: AgentProviderKind,
        runRequest: ACPRunRequest
    ) async throws -> Bool {
        let isCurrent = { [self] in
            isStartupStillCurrent(session: session, runID: runID, runAttemptID: runAttemptID)
                && session.acpController === controller
        }
        return try await Self.performConfigurationSequenceIfCurrent(
            isCurrent: isCurrent,
            operations: [
                { [self] in
                    try await applyExplicitSelectedModelIfNeeded(
                        runRequest,
                        agentKind: agentKind,
                        controller: controller,
                        runID: runID
                    )
                },
                {
                    let report = try await controller.applySessionModelParameterSelections(
                        runRequest.modelParameterSelections
                    )
                    try report.validateNoSkippedSelections()
                },
                {
                    await controller.setAutoApproveAllToolPermissions(
                        runRequest.autoApproveAllToolPermissions
                    )
                },
                { [self] in
                    try await applyRequestedSessionModeIfNeeded(
                        runRequest.sessionModeID,
                        controller: controller
                    )
                }
            ]
        )
    }

    /// Configuration calls can suspend on provider RPCs. Re-check ownership before and after
    /// every step so an attempt superseded during one response cannot continue with later writes.
    private static func performConfigurationSequenceIfCurrent(
        isCurrent: () -> Bool,
        operations: [() async throws -> Void]
    ) async throws -> Bool {
        for operation in operations {
            guard isCurrent() else { return false }
            try await operation()
            guard isCurrent() else { return false }
        }
        return true
    }

    private func applyRequestedSessionModeIfNeeded(
        _ requestedMode: String?,
        controller: ACPAgentSessionController
    ) async throws {
        if let requestedMode = requestedMode?.trimmingCharacters(in: .whitespacesAndNewlines), !requestedMode.isEmpty {
            try await controller.setSessionMode(requestedMode)
        }
    }

    private func applyExplicitSelectedModelIfNeeded(
        _ runRequest: ACPRunRequest,
        agentKind: AgentProviderKind,
        controller: ACPAgentSessionController,
        runID: UUID
    ) async throws {
        guard let model = try Self.explicitSelectedModel(
            agentKind: agentKind,
            modelString: runRequest.modelString
        ) else {
            return
        }
        log("applying \(agentKind.displayName) selected model=\(model)", runID: runID)
        // OpenCode advertises model-scoped parameter metadata (`effort`) only after a real model
        // set. When a pin is inherited, the ordinary same-model no-op skip would leave `effort`
        // unadvertised, the pin would land in `skipped`, and validation would throw before the
        // prompt. Force the selector RPC for OpenCode whenever selections are pending; other ACP
        // providers keep the skip. Covers fresh and continue runs (shared helper).
        try await controller.setSessionModel(
            model,
            forceRPC: agentKind == .openCode && !runRequest.modelParameterSelections.isEmpty
        )
    }

    private static func explicitSelectedModel(
        agentKind: AgentProviderKind,
        modelString: String?
    ) throws -> String? {
        guard agentKind == .openCode || agentKind == .cursor || agentKind == .grokBuild,
              let model = modelString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty,
              model.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
        else {
            return nil
        }
        if agentKind == .cursor,
           model.caseInsensitiveCompare(AgentModel.cursorAuto.rawValue) != .orderedSame,
           !CursorAIModelCatalog.contains(modelRaw: model)
        {
            throw AIProviderError.invalidConfiguration(
                detail: "Cursor model `\(model)` is not in this release's supported model catalog. Update RepoPrompt CE or choose Cursor Auto."
            )
        }
        if agentKind == .grokBuild,
           AgentACPModelRegistry.shared.resolvedSnapshot(for: .grokBuild)?.contains(rawModel: model) != true
        {
            // Grok has no provider-side alias surface: an unknown concrete model fails the
            // run instead of silently running Grok's current default.
            throw AIProviderError.invalidConfiguration(
                detail: "Grok Build model `\(model)` is not in the discovered model set. Refresh Grok Build models and retry."
            )
        }
        return model
    }

    private func promptFailureErrorText(
        outcome: TransientOperationResult,
        fallback: String
    ) -> String {
        let unexpectedStreamEnd = "ACP events stream ended unexpectedly."
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcomeError: String? = if case let .failed(errorText) = outcome {
            errorText?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            nil
        }
        guard let outcomeError,
              !outcomeError.isEmpty,
              outcomeError != unexpectedStreamEnd
        else {
            return trimmedFallback.isEmpty ? unexpectedStreamEnd : trimmedFallback
        }
        return outcomeError
    }

    private func consumeEvents(
        _ events: AsyncStream<NormalizedAgentRuntimeEvent>,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async -> TransientOperationResult {
        if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
            session.recordRunProgress(ownership: ownership, kind: .stageTransition, stage: .running)
        }
        for await event in events {
            guard session.runID == runID,
                  session.activeRunAttemptID == runAttemptID
            else {
                return .superseded
            }

            if let ownership = session.activeRunOwnership, ownership.attemptID == runAttemptID {
                session.recordRunProgress(ownership: ownership, kind: .providerEvent, stage: .running)
            }
            switch event {
            case let .stream(result):
                await hooks.transcript.handleHeadlessStreamResult(result, session, runID, runAttemptID)
            case let .approvalRequested(request):
                session.pendingApproval = request
                session.runState = .waitingForApproval
                setRunningStatus(nil, source: nil, session: session, urgent: true)
            case let .approvalCancelled(requestID):
                if session.pendingApproval?.requestID == requestID {
                    session.pendingApproval = nil
                    if session.runState == .waitingForApproval {
                        session.runState = .running
                        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
                    } else {
                        hooks.bindingObservation.updateBindings(session)
                    }
                }
            case let .terminal(state, errorText):
                if session.pendingSupersedingTurnCompletions > 0 {
                    session.pendingSupersedingTurnCompletions -= 1
                    if session.runState.isActive {
                        session.runState = .running
                        setRunningStatus("Thinking…", source: .transport, session: session, urgent: true)
                    }
                    continue
                }
                switch state {
                case .completed:
                    return .completed
                case .cancelled:
                    return .cancelled
                case .failed:
                    return .failed(errorText: errorText)
                default:
                    assertionFailure("ACP terminal event must carry a terminal run state")
                    return .failed(errorText: errorText)
                }
            }
        }

        return .failed(errorText: "ACP events stream ended unexpectedly.")
    }

    private func handleAcquireFailure(
        tabID _: UUID,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        lease _: MCPBootstrapLease,
        attachmentReservationID: UUID?
    ) async {
        guard let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else { return }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: .cancelled,
            source: "acp.acquireFailure",
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: {
                if session.acpController === controller {
                    session.acpController = nil
                }
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                return { await controller.shutdown() }
            }
        ))
    }

    private func settleTransientExecution(
        _ classification: TransientExecutionClassification,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController,
        attachmentReservationID: UUID?
    ) async {
        guard case let .terminal(outcome) = classification.report.result else { return }
        let terminalState: AgentSessionRunState = switch outcome.kind {
        case .completed:
            .completed
        case .cancelled:
            .cancelled
        case .failed:
            .failed
        }
        await finalize(
            session: session,
            runID: runID,
            runAttemptID: runAttemptID,
            controller: controller,
            attachmentReservationID: attachmentReservationID,
            terminalState: terminalState,
            errorText: classification.errorText,
            notifyTurnComplete: terminalState == .completed,
            shouldShutdownController: terminalState != .completed
        )
    }

    private func finalize(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController?,
        attachmentReservationID: UUID?,
        terminalState: AgentSessionRunState,
        errorText: String?,
        notifyTurnComplete: Bool,
        shouldShutdownController: Bool
    ) async {
        let finalizeErrorDescription = errorText ?? "nil"
        log("finalize requested state=\(terminalState.rawValue) error=\(finalizeErrorDescription)", runID: runID)
        guard let ownership = session.activeRunOwnership,
              ownership.attemptID == runAttemptID
        else {
            log("finalize ignored; session no longer owns run", runID: runID)
            return
        }
        let supportsSessionResume = terminalState == .completed && controller != nil
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: runID,
            terminalState: terminalState,
            source: "acp.finalize",
            errorText: errorText,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: true,
            supportsFollowUp: supportsSessionResume,
            notifyTurnComplete: notifyTurnComplete,
            prepareProviderState: {
                session.pendingSupersedingTurnCompletions = 0
                if terminalState != .completed {
                    if let controller, session.acpController === controller {
                        session.acpController = nil
                    }
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                } else if session.acpController == nil {
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                }
                return {
                    if shouldShutdownController, let controller {
                        await controller.shutdown()
                    }
                }
            },
            postCommit: { [weak self] in
                guard terminalState == .completed, let controller else { return }
                self?.armIdleTimer(for: session, controller: controller)
            }
        ))
    }

    // MARK: - Idle provider shutdown

    /// Arms the tab's idle timer after a completed run that kept `controller`, replacing the timer
    /// an earlier terminal armed. At a setting of 0 it only cancels that timer.
    private func armIdleTimer(for session: AgentTabSession, controller: ACPAgentSessionController) {
        // A terminal from a session object the tab has replaced must not cancel or replace the
        // current session's timer.
        guard idleRetirement.isSessionCurrent(session) else { return }
        idleTimers.cancel(session.tabID)
        guard session.acpController === controller, let interval = idleShutdownInterval() else { return }
        let anchor = idleRetirement.clock.now()
        scheduleIdleTimer(
            IdleTimerArm(controllerID: ObjectIdentifier(controller), anchor: anchor, deadline: anchor + interval),
            for: session
        )
    }

    private func idleShutdownInterval() -> Duration? {
        GlobalSettingsStore.idleProviderShutdownInterval(minutes: idleRetirement.shutdownMinutes())
    }

    /// Stores the timer task, cancelling the one it replaces. The task only decides and hands an
    /// idle controller to the shared retirement. It never awaits a shutdown, so cancelling or
    /// replacing it cannot cut a retirement short.
    private func scheduleIdleTimer(_ arm: IdleTimerArm, for session: AgentTabSession) {
        let tabID = session.tabID
        let clock = idleRetirement.clock
        idleTimers.set(tabID, token: arm.token, task: Task { @MainActor [weak self, weak session] in
            do {
                try await clock.sleepUntil(arm.deadline)
            } catch {
                self?.idleTimers.remove(tabID, ifToken: arm.token)
                return
            }
            await self?.handleIdleDeadline(arm, tabID: tabID, session: session)
        })
    }

    private func handleIdleDeadline(_ firedArm: IdleTimerArm, tabID: UUID, session: AgentTabSession?) async {
        guard idleTimers.hasTask(for: tabID, token: firedArm.token) else {
            reportIdleTimerOutcome(.stale, tabID: tabID)
            return
        }
        guard let session,
              idleRetirement.isSessionCurrent(session),
              let controller = session.acpController,
              ObjectIdentifier(controller) == firedArm.controllerID,
              let interval = idleShutdownInterval()
        else {
            endIdleTimer(firedArm, tabID: tabID)
            return
        }
        var arm = firedArm
        let settingDeadline = arm.anchor + interval
        if settingDeadline > idleRetirement.clock.now() {
            // The setting grew after the timer was armed: wait out the rest, counted from the anchor.
            rearmIdleTimer(arm, at: settingDeadline, for: session)
            return
        }
        let token = arm.token
        let result = await idleRetirement.retireIfIdle(
            session,
            .automaticIdle(anchor: arm.anchor),
            arm.controllerID
        ) {
            // A replacement timer or a switch to 0 during the controller probe stops the retirement.
            self.idleTimers.hasTask(for: tabID, token: token) && self.idleShutdownInterval() != nil
        }
        switch result {
        case .retiring:
            idleTimers.remove(tabID, ifToken: token)
            reportIdleTimerOutcome(.retired, tabID: tabID)
        case .blocked(.resumeUnsupported):
            // The agent keeps its process until a later completed turn arms a new timer, and no
            // deadline before then asks again.
            if session.runID == nil || resumeUnsupportedLoggedRunIDByTabID[tabID] != session.runID {
                resumeUnsupportedLoggedRunIDByTabID[tabID] = session.runID
                logKeptIdleProcess(.resumeUnsupported, arm: arm, session: session)
            }
            endIdleTimer(arm, tabID: tabID)
        case .alreadyGone, .superseded:
            endIdleTimer(arm, tabID: tabID)
        case let .blocked(blocker):
            guard idleTimers.hasTask(for: tabID, token: token), let interval = idleShutdownInterval() else {
                endIdleTimer(arm, tabID: tabID)
                return
            }
            if blocker == .missingProviderSessionID, !arm.loggedMissingProviderSessionID {
                arm.loggedMissingProviderSessionID = true
                logKeptIdleProcess(blocker, arm: arm, session: session)
            }
            rearmIdleTimer(arm, at: idleRetirement.clock.now() + interval, for: session)
        }
    }

    /// Logs at notice level why the timer keeps a process for longer than one interval: the agent
    /// can't reload a saved conversation, or the session has no stored conversation ID.
    /// `retireProviderIfIdle` logs every blocked automatic check at debug level.
    private func logKeptIdleProcess(
        _ blocker: AgentProviderRetirementBlocker,
        arm: IdleTimerArm,
        session: AgentTabSession
    ) {
        AgentProviderRetirement.log(
            "kept blocker=\(blocker.rawValue)",
            provider: "acp",
            tabID: session.tabID,
            runID: session.runID,
            controllerID: arm.controllerID,
            reason: .automaticIdle(anchor: arm.anchor)
        )
    }

    private func endIdleTimer(_ arm: IdleTimerArm, tabID: UUID) {
        idleTimers.remove(tabID, ifToken: arm.token)
        reportIdleTimerOutcome(.ended, tabID: tabID)
    }

    /// Re-arming is the timer task's last step: storing the new task cancels the running one.
    private func rearmIdleTimer(
        _ arm: IdleTimerArm,
        at deadline: ContinuousClock.Instant,
        for session: AgentTabSession
    ) {
        reportIdleTimerOutcome(.rearmed, tabID: session.tabID)
        scheduleIdleTimer(arm.rearmed(at: deadline), for: session)
    }

    private func reportIdleTimerOutcome(_ outcome: IdleTimerOutcome, tabID: UUID) {
        #if DEBUG
            test_idleTimerOutcomeObserver?(tabID, outcome)
        #endif
    }

    // MARK: - Tool Tracking (per-tab, using shared AgentToolTrackingController)

    private func startToolTracking(
        for session: AgentTabSession,
        runID: UUID,
        clientNameHint: String
    ) async {
        guard session.runID == runID, session.runState.isActive else { return }
        #if DEBUG
            print("[ACPAgentRunToolTracking] ACP startToolTracking session=\(session.activeAgentSessionID?.uuidString ?? "nil") tab=\(session.tabID.uuidString) agent=\(session.selectedAgent.rawValue) runID=\(runID.uuidString) clientHint=\(clientNameHint)")
        #endif
        resetACPToolCorrelation(for: session.tabID)
        toolTrackingRunIDByTabID[session.tabID] = runID
        let controller = toolTrackingByTabID[session.tabID] ?? {
            let c = AgentToolTrackingController()
            toolTrackingByTabID[session.tabID] = c
            return c
        }()
        await controller.startTracking(
            runID: runID,
            clientNameHint: clientNameHint,
            onCalled: { [weak self, weak session] invocationID, toolName, args in
                guard let self, let session else { return }
                handleTrackerToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
            },
            onCompleted: { [weak self, weak session] invocationID, toolName, args, resultJSON, isError in
                guard let self, let session else { return }
                handleTrackerToolResult(invocationID: invocationID, toolName: toolName, args: args, resultJSON: resultJSON, isError: isError, session: session)
            }
        )
    }

    private func prepareToolTrackingTeardown(
        for session: AgentTabSession,
        matchingRunID: UUID? = nil
    ) -> AgentRunAttemptTerminalResources.Teardown? {
        if let matchingRunID, toolTrackingRunIDByTabID[session.tabID] != matchingRunID {
            return nil
        }
        toolTrackingRunIDByTabID.removeValue(forKey: session.tabID)
        guard let controller = toolTrackingByTabID.removeValue(forKey: session.tabID) else { return nil }
        resetACPToolCorrelation(for: session.tabID)
        return { await controller.stopTracking() }
    }

    private func setRunningStatus(
        _ text: String?,
        source: AgentTabSession.RunningStatusSource?,
        session: AgentTabSession,
        urgent: Bool = false
    ) {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (normalized?.isEmpty == false) ? normalized : nil
        let normalizedSource = value == nil ? nil : source
        guard session.runningStatusText != value || session.runningStatusSource != normalizedSource else {
            if urgent {
                hooks.bindingObservation.updateBindings(session)
                hooks.presentation.requestUIRefresh(session.tabID, true)
            }
            return
        }
        session.runningStatusText = value
        session.runningStatusSource = normalizedSource
        hooks.bindingObservation.updateBindings(session)
        hooks.presentation.requestUIRefresh(session.tabID, urgent)
    }

    private func initialTransportStatusText(for _: AgentProviderKind) -> String {
        "Preparing…"
    }

    private func waitingForConnectionStatusText(for _: AgentProviderKind) -> String {
        "Waiting for connection…"
    }

    // MARK: - Tracker Callbacks

    private func handleTrackerToolCall(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        guard AgentToolTrackingSupport.isRepoPromptTool(toolName), !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        #if DEBUG
            if MCPIntegrationHelper.normalizedRepoPromptToolName(toolName) == "agent_run" {
                print("[ACPAgentRunToolTracking] ACP tracker call session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(invocationID.uuidString) tool=\(toolName) itemCountBefore=\(session.items.count)")
            }
        #endif
        toolTrackingHooks.flushPendingAssistantDelta(session)
        toolTrackingHooks.endActiveAssistantSegment(session)
        toolTrackingHooks.endActiveReasoningSegment(session)
        let argsJSON = AgentToolTrackingController.encodeArgsToJSON(args)
        let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        if let index = correlatedToolCallItemIndex(
            in: session,
            storedToolName: storedToolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            allowNameOnlyFallback: false
        ) {
            var updated = session.items[index]
            let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
            if let existingInvocationID = updated.toolInvocationID,
               existingInvocationID != invocationID
            {
                recordProviderInvocation(existingInvocationID, forTrackerInvocationID: invocationID, tabID: session.tabID)
                removeProviderPlaceholderInvocation(existingInvocationID, tabID: session.tabID)
            } else {
                updated.toolInvocationID = invocationID
            }
            updated.toolName = storedToolName
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            if updated.kind == .toolCall {
                updated.text = argsJSON ?? ""
            }
            if !hadArgs, hasAccountableToolPayload(argsJSON) {
                toolTrackingHooks.addToolInputTokens(argsJSON, session)
            }
            session.replaceItem(at: index, with: updated)
        } else if let index = correlatedToolResultItemIndex(
            in: session,
            storedToolName: storedToolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            allowNameOnlyFallback: false
        ) {
            var updated = session.items[index]
            let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
            if let existingInvocationID = updated.toolInvocationID,
               existingInvocationID != invocationID
            {
                recordProviderInvocation(existingInvocationID, forTrackerInvocationID: invocationID, tabID: session.tabID)
                removeProviderPlaceholderInvocation(existingInvocationID, tabID: session.tabID)
            } else {
                updated.toolInvocationID = invocationID
            }
            updated.toolName = storedToolName
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            if !hadArgs, hasAccountableToolPayload(argsJSON) {
                toolTrackingHooks.addToolInputTokens(argsJSON, session)
            }
            session.replaceItem(at: index, with: updated)
        } else {
            if hasAccountableToolPayload(argsJSON) {
                toolTrackingHooks.addToolInputTokens(argsJSON, session)
            }
            let toolItem = AgentChatItem.toolCall(
                name: storedToolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
        }
        toolTrackingHooks.requestUIRefresh(session.tabID, false)
        toolTrackingHooks.scheduleSave(session.tabID)
    }

    private func handleTrackerToolResult(
        invocationID: UUID,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        guard AgentToolTrackingSupport.isRepoPromptTool(toolName), !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        #if DEBUG
            if MCPIntegrationHelper.normalizedRepoPromptToolName(toolName) == "agent_run" {
                print("[ACPAgentRunToolTracking] ACP tracker result session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(invocationID.uuidString) tool=\(toolName) isError=\(isError) resultChars=\(resultJSON.count) itemCountBefore=\(session.items.count)")
            }
        #endif
        toolTrackingHooks.flushPendingAssistantDelta(session)
        toolTrackingHooks.endActiveAssistantSegment(session)
        toolTrackingHooks.endActiveReasoningSegment(session)
        let argsJSON = AgentToolTrackingController.encodeArgsToJSON(args)
        let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        let resolvedInvocationID = consumeProviderInvocation(forTrackerInvocationID: invocationID, tabID: session.tabID) ?? invocationID
        if let index = correlatedToolResultItemIndex(
            in: session,
            storedToolName: storedToolName,
            invocationID: resolvedInvocationID,
            argsJSON: argsJSON,
            allowNameOnlyFallback: true
        ) {
            var updated = session.items[index]
            let hadResult = hasNonEmptyPayload(updated.toolResultJSON)
            updated.kind = .toolResult
            if let existingInvocationID = updated.toolInvocationID,
               existingInvocationID != resolvedInvocationID
            {
                recordProviderInvocation(existingInvocationID, forTrackerInvocationID: invocationID, tabID: session.tabID)
            } else {
                updated.toolInvocationID = resolvedInvocationID
            }
            updated.toolName = storedToolName
            updated.toolResultJSON = resultJSON
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            updated.toolIsError = isError
            updated.text = resultJSON
            if !hadResult, hasNonEmptyPayload(resultJSON) {
                toolTrackingHooks.addToolOutputTokens(resultJSON, session)
            }
            session.replaceItem(at: index, with: updated)
        } else {
            if hasNonEmptyPayload(resultJSON) {
                toolTrackingHooks.addToolOutputTokens(resultJSON, session)
            }
            var toolResultItem = AgentChatItem.toolResult(
                name: storedToolName,
                invocationID: resolvedInvocationID,
                resultJSON: resultJSON,
                isError: isError,
                sequenceIndex: session.nextSequenceIndex
            )
            toolResultItem.toolArgsJSON = argsJSON
            session.appendItem(toolResultItem)
        }
        toolTrackingHooks.requestUIRefresh(session.tabID, false)
        toolTrackingHooks.scheduleSave(session.tabID)
    }

    private func indexedThenActiveTurnToolCandidates(
        indexedIndices: [Int],
        session: AgentTabSession,
        where predicate: (AgentChatItem) -> Bool
    ) -> (indices: [Int], inspectedItemCount: Int, usedFallbackScan: Bool) {
        let indexedMatches = indexedIndices.filter { predicate(session.items[$0]) }
        if !indexedMatches.isEmpty || !indexedIndices.isEmpty {
            return (indexedMatches, indexedIndices.count, false)
        }
        let fallback = session.activeTurnToolItemIndices(where: predicate)
        return (
            fallback.indices,
            indexedIndices.count + fallback.scannedItemCount,
            !fallback.indices.isEmpty
        )
    }

    private func correlatedToolCallItemIndex(
        in session: AgentTabSession,
        storedToolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        allowNameOnlyFallback: Bool
    ) -> Int? {
        var inspectedItemCount = 0
        if let invocationID {
            let candidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(invocationID: invocationID),
                session: session,
                where: {
                    $0.kind == .toolCall
                        && $0.toolInvocationID == invocationID
                        && self.shouldUpdateExistingToolCall(
                            $0,
                            storedToolName: storedToolName,
                            argsJSON: argsJSON,
                            tabID: session.tabID
                        )
                }
            )
            inspectedItemCount += candidates.inspectedItemCount
            if let index = candidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: candidates.usedFallbackScan ? "invocation_id_active_turn_scan" : "invocation_id",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        if let argsJSON {
            let signature = toolInvocationSignature(toolName: storedToolName, argsJSON: argsJSON)
            let candidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(
                    signature: signature,
                    pendingCallsOnly: true
                ),
                session: session,
                where: {
                    $0.kind == .toolCall
                        && self.toolInvocationSignature(toolName: $0.toolName, argsJSON: $0.toolArgsJSON) == signature
                }
            )
            inspectedItemCount += candidates.inspectedItemCount
            if let index = candidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: candidates.usedFallbackScan ? "signature_active_turn_scan" : "signature",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        if let argsJSON,
           hasAccountableToolPayload(argsJSON)
        {
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(storedToolName)
            let placeholderCandidates = session.activeTurnToolItemIndices(where: { item in
                item.kind == .toolCall
                    && self.isProviderPlaceholderInvocation(item.toolInvocationID, tabID: session.tabID)
                    && self.isPlaceholderToolArgs(item.toolArgsJSON)
                    && AgentTabSession.normalizedToolCorrelationName(item.toolName) == normalizedToolName
            })
            inspectedItemCount += placeholderCandidates.scannedItemCount
            if placeholderCandidates.indices.count == 1 {
                MCPToolObserverAttributionContext.record(
                    correlationPath: "placeholder_active_turn_scan",
                    scannedItemCount: inspectedItemCount
                )
                return placeholderCandidates.indices[0]
            }
        }
        if allowNameOnlyFallback {
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(storedToolName)
            let fallback = session.activeTurnToolItemIndices(where: {
                $0.kind == .toolCall
                    && AgentTabSession.normalizedToolCorrelationName($0.toolName) == normalizedToolName
            })
            inspectedItemCount += fallback.scannedItemCount
            MCPToolObserverAttributionContext.record(
                correlationPath: fallback.lastIndex == nil ? "none" : "name_active_turn_scan",
                scannedItemCount: inspectedItemCount
            )
            return fallback.lastIndex
        }
        MCPToolObserverAttributionContext.record(
            correlationPath: "none",
            scannedItemCount: inspectedItemCount
        )
        return nil
    }

    private func correlatedToolResultItemIndex(
        in session: AgentTabSession,
        storedToolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        allowNameOnlyFallback: Bool
    ) -> Int? {
        var inspectedItemCount = 0
        if let invocationID {
            let callCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(invocationID: invocationID),
                session: session,
                where: {
                    $0.kind == .toolCall
                        && $0.toolInvocationID == invocationID
                        && self.shouldUpdateExistingToolCall(
                            $0,
                            storedToolName: storedToolName,
                            argsJSON: argsJSON,
                            tabID: session.tabID
                        )
                }
            )
            inspectedItemCount += callCandidates.inspectedItemCount
            if let index = callCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: callCandidates.usedFallbackScan
                        ? "invocation_id_call_active_turn_scan"
                        : "invocation_id_call",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
            let resultCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: session.indexedToolItemIndices(invocationID: invocationID),
                session: session,
                where: {
                    $0.kind == .toolResult
                        && $0.toolInvocationID == invocationID
                        && self.shouldUpdateExistingToolResult(
                            $0,
                            storedToolName: storedToolName,
                            argsJSON: argsJSON,
                            tabID: session.tabID
                        )
                }
            )
            inspectedItemCount += resultCandidates.inspectedItemCount
            if let index = resultCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: resultCandidates.usedFallbackScan
                        ? "invocation_id_result_active_turn_scan"
                        : "invocation_id_result",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        let signature = toolInvocationSignature(toolName: storedToolName, argsJSON: argsJSON)
        if argsJSON != nil {
            let signatureIndices = session.indexedToolItemIndices(signature: signature)
            let callCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: signatureIndices,
                session: session,
                where: {
                    $0.kind == .toolCall
                        && self.toolInvocationSignature(toolName: $0.toolName, argsJSON: $0.toolArgsJSON) == signature
                }
            )
            inspectedItemCount += callCandidates.inspectedItemCount
            if let index = callCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: callCandidates.usedFallbackScan
                        ? "signature_call_active_turn_scan"
                        : "signature_call",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
            let resultCandidates = indexedThenActiveTurnToolCandidates(
                indexedIndices: signatureIndices,
                session: session,
                where: {
                    $0.kind == .toolResult
                        && self.toolInvocationSignature(toolName: $0.toolName, argsJSON: $0.toolArgsJSON) == signature
                }
            )
            inspectedItemCount += resultCandidates.inspectedItemCount
            if let index = resultCandidates.indices.last {
                MCPToolObserverAttributionContext.record(
                    correlationPath: resultCandidates.usedFallbackScan
                        ? "signature_result_active_turn_scan"
                        : "signature_result",
                    scannedItemCount: inspectedItemCount
                )
                return index
            }
        }
        if allowNameOnlyFallback {
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(storedToolName)
            let fallback = session.activeTurnToolItemIndices(where: {
                $0.kind == .toolCall
                    && AgentTabSession.normalizedToolCorrelationName($0.toolName) == normalizedToolName
            })
            inspectedItemCount += fallback.scannedItemCount
            MCPToolObserverAttributionContext.record(
                correlationPath: fallback.lastIndex == nil ? "none" : "name_active_turn_scan",
                scannedItemCount: inspectedItemCount
            )
            return fallback.lastIndex
        }
        MCPToolObserverAttributionContext.record(
            correlationPath: "none",
            scannedItemCount: inspectedItemCount
        )
        return nil
    }

    private func shouldUpdateExistingToolCall(
        _ item: AgentChatItem,
        storedToolName: String,
        argsJSON: String?,
        tabID: UUID
    ) -> Bool {
        guard item.kind == .toolCall else { return false }
        return hasExactToolInvocationSignature(item, storedToolName: storedToolName, argsJSON: argsJSON)
            || hasSameNormalizedToolName(item.toolName, storedToolName)
            || isKnownProviderPlaceholder(item, tabID: tabID)
    }

    private func shouldUpdateExistingToolResult(
        _ item: AgentChatItem,
        storedToolName: String,
        argsJSON: String?,
        tabID: UUID
    ) -> Bool {
        guard item.kind == .toolResult else { return false }
        if hasExactToolInvocationSignature(item, storedToolName: storedToolName, argsJSON: argsJSON) {
            return true
        }
        switch AgentTranscriptToolNormalizer.status(for: item) {
        case .pending, .running:
            return hasSameNormalizedToolName(item.toolName, storedToolName)
                || isKnownProviderPlaceholder(item, tabID: tabID)
        case .success, .warning, .failed, .cancelled, .unknown:
            return false
        }
    }

    private func hasExactToolInvocationSignature(
        _ item: AgentChatItem,
        storedToolName: String,
        argsJSON: String?
    ) -> Bool {
        toolInvocationSignature(toolName: item.toolName, argsJSON: item.toolArgsJSON)
            == toolInvocationSignature(toolName: storedToolName, argsJSON: argsJSON)
    }

    private func hasSameNormalizedToolName(_ existingToolName: String?, _ incomingToolName: String) -> Bool {
        let existing = MCPIntegrationHelper.normalizedRepoPromptToolName(existingToolName ?? "")
        let incoming = MCPIntegrationHelper.normalizedRepoPromptToolName(incomingToolName)
        return !existing.isEmpty && existing == incoming
    }

    private func isKnownProviderPlaceholder(_ item: AgentChatItem, tabID: UUID) -> Bool {
        isProviderPlaceholderInvocation(item.toolInvocationID, tabID: tabID)
            && isPlaceholderToolArgs(item.toolArgsJSON)
    }

    private func recordProviderInvocation(_ providerInvocationID: UUID, forTrackerInvocationID trackerInvocationID: UUID, tabID: UUID) {
        var mappings = acpProviderInvocationByTrackerInvocationIDByTabID[tabID, default: [:]]
        mappings[trackerInvocationID] = providerInvocationID
        acpProviderInvocationByTrackerInvocationIDByTabID[tabID] = mappings
    }

    private func recordProviderPlaceholderInvocationIfNeeded(_ invocationID: UUID?, argsJSON: String?, tabID: UUID) {
        guard let invocationID, isPlaceholderToolArgs(argsJSON) else { return }
        var placeholders = acpProviderPlaceholderInvocationIDsByTabID[tabID, default: []]
        placeholders.insert(invocationID)
        acpProviderPlaceholderInvocationIDsByTabID[tabID] = placeholders
    }

    private func removeProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) {
        guard let invocationID,
              var placeholders = acpProviderPlaceholderInvocationIDsByTabID[tabID] else { return }
        placeholders.remove(invocationID)
        acpProviderPlaceholderInvocationIDsByTabID[tabID] = placeholders.isEmpty ? nil : placeholders
    }

    private func isProviderPlaceholderInvocation(_ invocationID: UUID?, tabID: UUID) -> Bool {
        guard let invocationID else { return false }
        return acpProviderPlaceholderInvocationIDsByTabID[tabID]?.contains(invocationID) == true
    }

    private func consumeProviderInvocation(forTrackerInvocationID trackerInvocationID: UUID, tabID: UUID) -> UUID? {
        guard var mappings = acpProviderInvocationByTrackerInvocationIDByTabID[tabID] else { return nil }
        let providerInvocationID = mappings.removeValue(forKey: trackerInvocationID)
        acpProviderInvocationByTrackerInvocationIDByTabID[tabID] = mappings.isEmpty ? nil : mappings
        return providerInvocationID
    }

    private func resetACPToolCorrelation(for tabID: UUID) {
        acpProviderInvocationByTrackerInvocationIDByTabID[tabID] = nil
        acpProviderPlaceholderInvocationIDsByTabID[tabID] = nil
    }

    private func toolInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        AgentTabSession.canonicalToolInvocationSignature(
            toolName: toolName,
            argsJSON: argsJSON
        )
    }

    private func hasNonEmptyPayload(_ payload: String?) -> Bool {
        payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func hasAccountableToolPayload(_ payload: String?) -> Bool {
        hasNonEmptyPayload(payload) && !isPlaceholderToolArgs(payload)
    }

    private func isPlaceholderToolArgs(_ payload: String?) -> Bool {
        guard let payload = payload?.trimmingCharacters(in: .whitespacesAndNewlines), !payload.isEmpty else {
            return true
        }
        return canonicalizedJSON(payload) == "{}"
    }

    private func canonicalizedJSON(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard JSONSerialization.isValidJSONObject(object),
              let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let canonical = String(data: canonicalData, encoding: .utf8)
        else {
            return raw
        }
        return canonical
    }

    #if DEBUG
        func testHandleTrackerToolCall(
            invocationID: UUID,
            toolName: String,
            args: [String: Value]?,
            session: AgentTabSession
        ) {
            handleTrackerToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
        }

        func testHandleTrackerToolResult(
            invocationID: UUID,
            toolName: String,
            args: [String: Value]?,
            resultJSON: String,
            isError: Bool,
            session: AgentTabSession
        ) {
            handleTrackerToolResult(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
        }

        func testSyncACPSelectedModelFromRegistryIfNeeded(
            agentKind: AgentProviderKind,
            session: AgentTabSession
        ) -> Bool {
            syncACPSelectedModelFromRegistryIfNeeded(agentKind: agentKind, session: session)
        }

        static func testClassifyTransientTerminal(
            state: AgentSessionRunState,
            errorText: String?
        ) async -> (
            result: DomainAgentRunExecutionResult,
            errorText: String?,
            trace: [DomainAgentRunExecutionTraceEvent]
        ) {
            let operationResult: TransientOperationResult = switch state {
            case .completed:
                .completed
            case .cancelled:
                .cancelled
            case .failed:
                .failed(errorText: errorText)
            default:
                fatalError("Test requires a terminal ACP state")
            }
            let classification = await executeTransientOperation { operationResult }
            return (
                classification.report.result,
                classification.errorText,
                classification.report.trace
            )
        }

        static func testClassifyTransientSupersession() async -> (
            result: DomainAgentRunExecutionResult,
            errorText: String?,
            trace: [DomainAgentRunExecutionTraceEvent]
        ) {
            let classification = await executeTransientOperation { .superseded }
            return (
                classification.report.result,
                classification.errorText,
                classification.report.trace
            )
        }

        static func testValidateModelParameterApplicationReport(
            _ report: ACPModelParameterApplicationReport
        ) throws {
            try report.validateNoSkippedSelections()
        }

        static func testPerformConfigurationSequenceIfCurrent(
            isCurrent: () -> Bool,
            operations: [() async throws -> Void]
        ) async throws -> Bool {
            try await performConfigurationSequenceIfCurrent(
                isCurrent: isCurrent,
                operations: operations
            )
        }

        static func testExplicitSelectedModel(
            agentKind: AgentProviderKind,
            modelString: String?
        ) throws -> String? {
            try explicitSelectedModel(agentKind: agentKind, modelString: modelString)
        }
    #endif

    // MARK: - Provider Stream Tool Event Handling

    private func syncACPSelectedModelFromRegistryIfNeeded(
        agentKind: AgentProviderKind,
        session: AgentTabSession
    ) -> Bool {
        guard let providerID = agentKind.acpProviderID,
              providerID != .cursor,
              let snapshot = AgentACPModelRegistry.shared.resolvedSnapshot(for: providerID)
        else {
            return false
        }
        let selectedModelRaw = session.selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = selectedModelRaw.isEmpty
            || selectedModelRaw.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return false }
        if let preferredModelRaw = snapshot.preferredModelRaw,
           session.selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame
        {
            session.selectedModelRaw = preferredModelRaw
            return true
        }
        if !snapshot.contains(rawModel: session.selectedModelRaw) {
            session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agentKind)
            return true
        }
        return false
    }

    @discardableResult
    func handleToolStreamEvent(
        _ event: AgentToolStreamEvent,
        session: AgentTabSession
    ) -> Bool {
        // ACP provider events carry the provider's tool invocation IDs, while the
        // MCP tracker sees RepoPrompt's internal invocation IDs. Render explicit
        // RepoPrompt tool cards here so AgentModeViewModel can remain provider-neutral.
        switch event {
        case let .toolCall(call):
            guard AgentToolTrackingSupport.isRepoPromptTool(call.toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(call.toolName) else { return true }
            #if DEBUG
                if MCPIntegrationHelper.normalizedRepoPromptToolName(call.toolName) == "agent_run" {
                    print("[ACPAgentRunToolTracking] ACP provider tool_call session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(call.invocationID?.uuidString ?? "nil") tool=\(call.toolName) argsChars=\(call.argsJSON?.count ?? 0) itemCountBefore=\(session.items.count)")
                }
            #endif
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(call.toolName) ?? call.toolName
            if let index = correlatedToolCallItemIndex(
                in: session,
                storedToolName: storedToolName,
                invocationID: call.invocationID,
                argsJSON: call.argsJSON,
                allowNameOnlyFallback: false
            ) {
                var updated = session.items[index]
                let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
                if let trackerInvocationID = updated.toolInvocationID,
                   let providerInvocationID = call.invocationID,
                   trackerInvocationID != providerInvocationID
                {
                    recordProviderInvocation(providerInvocationID, forTrackerInvocationID: trackerInvocationID, tabID: session.tabID)
                    updated.toolInvocationID = providerInvocationID
                } else {
                    updated.toolInvocationID = updated.toolInvocationID ?? call.invocationID
                }
                updated.toolName = storedToolName
                updated.toolArgsJSON = call.argsJSON ?? updated.toolArgsJSON
                if updated.kind == .toolCall {
                    updated.text = call.argsJSON ?? ""
                }
                if !hadArgs, hasAccountableToolPayload(call.argsJSON) {
                    toolTrackingHooks.addToolInputTokens(call.argsJSON, session)
                }
                session.replaceItem(at: index, with: updated)
            } else if let index = correlatedToolResultItemIndex(
                in: session,
                storedToolName: storedToolName,
                invocationID: call.invocationID,
                argsJSON: call.argsJSON,
                allowNameOnlyFallback: false
            ) {
                var updated = session.items[index]
                let hadArgs = hasAccountableToolPayload(updated.toolArgsJSON)
                if let trackerInvocationID = updated.toolInvocationID,
                   let providerInvocationID = call.invocationID,
                   trackerInvocationID != providerInvocationID
                {
                    recordProviderInvocation(providerInvocationID, forTrackerInvocationID: trackerInvocationID, tabID: session.tabID)
                    updated.toolInvocationID = providerInvocationID
                } else {
                    updated.toolInvocationID = updated.toolInvocationID ?? call.invocationID
                }
                updated.toolName = storedToolName
                updated.toolArgsJSON = call.argsJSON ?? updated.toolArgsJSON
                if !hadArgs, hasAccountableToolPayload(call.argsJSON) {
                    toolTrackingHooks.addToolInputTokens(call.argsJSON, session)
                }
                session.replaceItem(at: index, with: updated)
            } else {
                if hasAccountableToolPayload(call.argsJSON) {
                    toolTrackingHooks.addToolInputTokens(call.argsJSON, session)
                }
                let toolItem = AgentChatItem.toolCall(
                    name: storedToolName,
                    invocationID: call.invocationID,
                    argsJSON: call.argsJSON,
                    sequenceIndex: session.nextSequenceIndex
                )
                session.appendItem(toolItem)
                recordProviderPlaceholderInvocationIfNeeded(call.invocationID, argsJSON: call.argsJSON, tabID: session.tabID)
            }
            toolTrackingHooks.requestUIRefresh(session.tabID, false)
            toolTrackingHooks.scheduleSave(session.tabID)
            return true

        case let .toolResult(result):
            guard AgentToolTrackingSupport.isRepoPromptTool(result.toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(result.toolName) else { return true }
            #if DEBUG
                if MCPIntegrationHelper.normalizedRepoPromptToolName(result.toolName) == "agent_run" {
                    print("[ACPAgentRunToolTracking] ACP provider tool_result session=\(session.activeAgentSessionID?.uuidString ?? "nil") invocation=\(result.invocationID?.uuidString ?? "nil") tool=\(result.toolName) isError=\(result.isError) resultChars=\(result.resultJSON.count) itemCountBefore=\(session.items.count)")
                }
            #endif
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            removeProviderPlaceholderInvocation(result.invocationID, tabID: session.tabID)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(result.toolName) ?? result.toolName
            if let index = correlatedToolResultItemIndex(
                in: session,
                storedToolName: storedToolName,
                invocationID: result.invocationID,
                argsJSON: result.argsJSON,
                allowNameOnlyFallback: true
            ) {
                var updated = session.items[index]
                let hadResult = hasNonEmptyPayload(updated.toolResultJSON)
                updated.kind = .toolResult
                updated.toolName = storedToolName
                updated.toolInvocationID = updated.toolInvocationID ?? result.invocationID
                updated.toolResultJSON = result.resultJSON
                updated.toolArgsJSON = result.argsJSON ?? updated.toolArgsJSON
                updated.toolIsError = result.isError
                updated.text = result.resultJSON
                if !hadResult, hasNonEmptyPayload(result.resultJSON) {
                    toolTrackingHooks.addToolOutputTokens(result.resultJSON, session)
                }
                session.replaceItem(at: index, with: updated)
            } else {
                if hasNonEmptyPayload(result.resultJSON) {
                    toolTrackingHooks.addToolOutputTokens(result.resultJSON, session)
                }
                var toolResultItem = AgentChatItem.toolResult(
                    name: storedToolName,
                    invocationID: result.invocationID,
                    resultJSON: result.resultJSON,
                    isError: result.isError,
                    sequenceIndex: session.nextSequenceIndex
                )
                toolResultItem.toolArgsJSON = result.argsJSON
                session.appendItem(toolResultItem)
            }
            toolTrackingHooks.requestUIRefresh(session.tabID, false)
            toolTrackingHooks.scheduleSave(session.tabID)
            return true

        case let .legacyEvent(legacy):
            guard AgentToolTrackingSupport.isRepoPromptTool(legacy.toolName) else { return false }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(legacy.toolName) else { return true }
            toolTrackingHooks.flushPendingAssistantDelta(session)
            toolTrackingHooks.endActiveAssistantSegment(session)
            toolTrackingHooks.endActiveReasoningSegment(session)
            let storedToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(legacy.toolName) ?? legacy.toolName
            let toolItem = AgentChatItem.toolCall(
                name: storedToolName,
                argsJSON: nil,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
            toolTrackingHooks.requestUIRefresh(session.tabID, false)
            toolTrackingHooks.scheduleSave(session.tabID)
            return true
        }
    }
}

/// Issues the respawn admissions of follow-up turns. Every turn of a process run shares its run ID,
/// and the MCP policy operations a turn settles with are keyed by run ID. An earlier turn's
/// terminal teardown may still be pending when the next turn starts, and its lease may still be
/// acquiring. Each admission's arming and settlement both wait for its predecessor's settlement,
/// so a turn installs its policy only after every earlier turn has settled.
/// ``MCPBootstrapLease/acquireOnEstablishedRoute()`` describes how that order keeps an earlier
/// turn's cleanup and installation away from a later turn's policy.
@MainActor
final class ACPFollowUpRespawnAdmissions {
    private var latestUnsettledByRunID: [UUID: ACPFollowUpRespawnAdmission] = [:]

    init() {
        #if DEBUG
            Self.debugIssuers.add(self)
        #endif
    }

    #if DEBUG
        /// Every live issuer, so a test can see a runner's admissions without reaching through it.
        private static let debugIssuers = NSHashTable<ACPFollowUpRespawnAdmissions>.weakObjects()

        /// Whether any issuer still tracks an unsettled admission for `runID`.
        static func debugTracksUnsettledAdmission(forRunID runID: UUID) -> Bool {
            debugIssuers.allObjects.contains { $0.latestUnsettledByRunID[runID] != nil }
        }
    #endif

    /// Nil for providers whose MCP transport opens only at the first prompt; those route each turn
    /// through their own deferred lease.
    func make(
        agentKind: AgentProviderKind,
        runID: UUID,
        makeLease: (_ runID: UUID) -> MCPBootstrapLease
    ) -> ACPFollowUpRespawnAdmission? {
        guard agentKind.requiresPrePromptAgentModeMCPRouting,
              let clientName = agentKind.mcpClientNameHint
        else {
            return nil
        }
        let admission = ACPFollowUpRespawnAdmission(
            lease: makeLease(runID),
            clientName: clientName,
            runID: runID,
            predecessor: latestUnsettledByRunID[runID],
            issuer: self
        )
        latestUnsettledByRunID[runID] = admission
        return admission
    }

    fileprivate func didSettle(_ admission: ACPFollowUpRespawnAdmission) {
        if latestUnsettledByRunID[admission.runID] === admission {
            latestUnsettledByRunID.removeValue(forKey: admission.runID)
        }
    }
}

/// The run-owned policy a pre-prompt-routed provider arms for a follow-up turn on a reused session.
/// That provider's MCP helper stays connected and routed across turns, so the policy only admits a
/// helper that respawns during the turn. Settling the turn removes the policy if no connection
/// consumed it, including one whose installation was still in flight when the turn settled, and
/// leaves the established route in place; cancellation ends the run's routing as a cancelled fresh
/// start does.
@MainActor
final class ACPFollowUpRespawnAdmission {
    let runID: UUID
    private let lease: MCPBootstrapLease
    private let clientName: String
    private var predecessor: ACPFollowUpRespawnAdmission?
    private weak var issuer: ACPFollowUpRespawnAdmissions?
    private var settlement: Task<Void, Never>?
    #if DEBUG
        /// How many of this turn's callers, its arming and its settlement, are waiting for its
        /// predecessor's settlement.
        private(set) var debugPredecessorSettlementWaiterCount = 0
    #endif

    fileprivate init(
        lease: MCPBootstrapLease,
        clientName: String,
        runID: UUID,
        predecessor: ACPFollowUpRespawnAdmission?,
        issuer: ACPFollowUpRespawnAdmissions
    ) {
        self.lease = lease
        self.clientName = clientName
        self.runID = runID
        self.predecessor = predecessor
        self.issuer = issuer
    }

    /// The established route already serves the turn, so a policy that cannot be armed does not
    /// fail it; only a respawned helper loses admission.
    @discardableResult
    func arm() async -> Bool {
        await settlePredecessor()
        guard await lease.acquireOnEstablishedRoute() else { return false }
        await lease.releaseGateForDeferredRouting()
        return true
    }

    func settle(_ terminalState: AgentSessionRunState) async {
        await settle(revokingRun: terminalState == .cancelled)
    }

    /// The first settlement wins; a later call waits for it to finish.
    private func settle(revokingRun: Bool) async {
        if settlement == nil {
            settlement = Task {
                await settlePredecessor()
                if revokingRun {
                    await lease.cancelAndCleanup()
                } else {
                    // Release, then clear: the order
                    // ``MCPBootstrapLease/acquireOnEstablishedRoute()`` requires of the releaser.
                    await lease.releaseWithoutRoutingWait()
                    await ServerNetworkManager.shared.clearClientConnectionPolicy(for: clientName, runID: runID)
                }
                issuer?.didSettle(self)
            }
        }
        await settlement?.value
    }

    /// A successor turn exists only while its run is still live, so a predecessor that has not
    /// settled by then keeps the run's route whatever its own terminal state. The predecessor stays
    /// referenced until its settlement has finished, so this turn's arming and its settlement both
    /// wait for it.
    private func settlePredecessor() async {
        guard let predecessor else { return }
        #if DEBUG
            debugPredecessorSettlementWaiterCount += 1
            defer { debugPredecessorSettlementWaiterCount -= 1 }
        #endif
        await predecessor.settle(revokingRun: false)
        self.predecessor = nil
    }
}
