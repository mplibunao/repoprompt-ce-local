import Foundation
import OSLog
import RepoPromptDomainRuntime

@MainActor
final class AgentModeRunService {
    struct Dependencies {
        let windowID: Int
        let headlessProviderFactory: AgentModeViewModel.HeadlessProviderFactory
        let acpProviderFactory: AgentModeViewModel.ACPProviderFactory
        let acpControllerFactory: AgentModeViewModel.ACPControllerFactory
        let connectionPolicyInstaller: AgentModeViewModel.ConnectionPolicyInstaller
        let expectedPIDPolicyArmer: (MCPBootstrapLeaseSpec) async -> Bool
        let mcpServerEnabler: AgentModeViewModel.MCPServerEnabler
        /// Codex's first readiness check, which reports why readiness failed. `nil` adapts
        /// `mcpServerEnabler`, whose `false` carries no cause.
        let codexReadinessRequirement: AgentModeViewModel.MCPServerReadinessRequirement?
        let workspacePathProvider: (AgentTabSession) throws -> String?
        let codexCoordinator: CodexAgentModeCoordinator
        let claudeCoordinator: ClaudeAgentModeCoordinator
        let shouldManageCodexTooling: Bool
        let providerRuntimePermissionResolver: (_ agent: AgentProviderKind, _ profile: AgentProviderPermissionProfile) -> AgentProviderRuntimePermissionBinding
        /// Promotes an immutable launch review snapshot to the exact process run before its MCP
        /// bootstrap lease can expose nested tools.
        let bindPendingOracleReviewContext: (_ tabID: UUID, _ runID: UUID) -> Void
        let cancelMCPToolsForRun: (_ runID: UUID, _ reason: String) -> Void
        /// Waits until the given runID has zero active MCP tool executions.
        /// Throws `CancellationError` if the calling Task is cancelled.
        let awaitNoActiveMCPTools: (_ runID: UUID) async throws -> Void
        /// Returns whether the parent run is currently blocked in child `agent_run.wait` scopes.
        let activeAgentRunWaitQuery: (_ runID: UUID) -> Bool
        /// Bounded wait for child `agent_run.wait` scopes to drain before Claude native interrupt.
        let childAgentRunWaitDrainTimeoutSeconds: TimeInterval
        /// How long a Claude steer waits, in all, for the attempt's first message to be registered
        /// and for Claude Code to report how it takes a steer. The app gives Claude Code's MCP
        /// servers 30 seconds to start, and Claude Code reports only after that.
        let claudeSteeringDeliveryTimeoutSeconds: TimeInterval
        /// The setting, clock and view-model calls the ACP idle timer uses.
        let acpIdleRetirement: ACPIntegratedAgentModeRunner.IdleRetirementHost
    }

    /// Neutral command/cancellation contracts shared with the direct/headless
    /// composition. See `DomainAgentRunExecutionContracts`.
    typealias CancellationIntent = DomainAgentRunCancellationIntent
    typealias CancellationCompletion = DomainAgentRunCancellationCompletion

    private let dependencies: Dependencies
    private let hooks: Hooks
    private let headlessRunner: HeadlessAgentModeRunner
    private let codexRunner: CodexIntegratedAgentModeRunner
    private let claudeRunner: ClaudeIntegratedAgentModeRunner
    private let acpRunner: ACPIntegratedAgentModeRunner
    private let terminalCommitBarrier: AgentRunTerminalCommitBarrier

    private static let enableSteeringDebugLogging = false
    private static let claudeSteeringLogger = Logger(subsystem: "com.repoprompt.agents", category: "ClaudeSteering")

    /// The error row for a Claude steer whose delivery wasn't known within
    /// `claudeSteeringDeliveryTimeoutSeconds`.
    static let claudeSteeringDeliveryTimeoutMessage = "Your message wasn't sent because Claude Code didn't get ready to take it in time. It's back in the message box. Send it again when the current reply ends, or stop the reply first."

    /// Why messages went back unsent. Follow-ups and ACP steers only use `runEnded`. A message sent
    /// through `agent_run` has no message box to go back to, so its caller reads `agentRunNote` in
    /// the run's status text, and so does its error row when it has one.
    enum ClaudeUnsentSteerReason: Equatable {
        /// Stop, a newer attempt, or the end of the run came first.
        case runEnded
        /// The run began to wait for the user or for `agent_run`, which takes no steer.
        case runAwaitsInput
        /// Claude Code didn't say how it takes a steer within `claudeSteeringDeliveryTimeoutSeconds`.
        case timedOut
        /// The process the steer was meant for stopped or changed.
        case targetLost
        /// The process has to be replaced for changed settings, and still works on an earlier steer.
        case blockedByEarlierSteer
        /// The running reply couldn't be interrupted safely to send it.
        case notInterrupted
        /// The send failed before anything was written, with this error row.
        case sendFailed(String)

        var agentRunNote: String {
            let why = switch self {
            case .runEnded: "the run ended before it was sent."
            case .runAwaitsInput: "the run began to wait for an answer before it was sent."
            case .timedOut: "Claude Code didn't get ready to take it in time."
            case .targetLost: "the Claude Code process it was meant for stopped or changed."
            case .blockedByEarlierSteer: "the permission or launch settings changed while Claude Code still works on an earlier message. Send it again once that message is answered."
            case .notInterrupted: "the running reply couldn't be interrupted safely to send it."
            case let .sendFailed(message): message
            }
            return "A message sent with agent_run wasn't delivered: \(why)"
        }
    }

    /// What `agent_run` reports about a steer whose write had begun when its run ended, so nobody
    /// knows whether Claude Code has it.
    static let uncertainAgentRunSteerNote = "A message sent with agent_run may or may not have been delivered: the run ended while it was being sent."

    private func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard Self.enableSteeringDebugLogging else { return }
            print(message())
        #endif
    }

    init(
        dependencies: Dependencies,
        hooks: Hooks,
        toolTrackingHooks: AgentToolTrackingHooks
    ) {
        self.dependencies = dependencies
        self.hooks = hooks
        let terminalCommitBarrier = AgentRunTerminalCommitBarrier()
        self.terminalCommitBarrier = terminalCommitBarrier
        dependencies.codexCoordinator.installTerminalCommitBarrier(
            terminalCommitBarrier,
            terminalSessionBinder: { hooks.bindTerminalSession($0) }
        )
        headlessRunner = HeadlessAgentModeRunner(
            headlessProviderFactory: dependencies.headlessProviderFactory,
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier
        )
        codexRunner = CodexIntegratedAgentModeRunner(
            readinessRequirement: dependencies.codexReadinessRequirement
                ?? AgentModeViewModel.readinessRequirement(adapting: dependencies.mcpServerEnabler),
            codexCoordinator: dependencies.codexCoordinator,
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier
        )
        claudeRunner = ClaudeIntegratedAgentModeRunner(
            claudeCoordinator: dependencies.claudeCoordinator,
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier
        )
        acpRunner = ACPIntegratedAgentModeRunner(
            hooks: hooks,
            terminalCommitBarrier: terminalCommitBarrier,
            toolTrackingHooks: toolTrackingHooks,
            providerFactory: dependencies.acpProviderFactory,
            controllerFactory: dependencies.acpControllerFactory,
            idleRetirement: dependencies.acpIdleRetirement
        )
        claudeRunner.settleSteeringBeforeTerminalCommit = { [weak self] session, attemptID, returnsFollowUps in
            self?.settleClaudeSteeringBeforeTerminalCommit(
                session: session,
                attemptID: attemptID,
                returnsFollowUps: returnsFollowUps
            )
        }
    }

    @discardableResult
    func startRun(
        tabID: UUID,
        session: AgentTabSession,
        initialUserMessage: String,
        initialMessageForRun: String,
        attachments: [AgentImageAttachment],
        codexFallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        submissionID: UUID? = nil,
        preparedClaudeEvents: ClaudeAttemptEventReservation? = nil
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        assert(session.tabID == tabID, "AgentModeRunService.startRun requires the originating tab ID to match the AgentTabSession tab ID")
        // A Claude inbox the host reserved goes to the Claude runner, or back to its listener.
        var claudeEventsTransferred = false
        defer {
            if !claudeEventsTransferred, let preparedClaudeEvents {
                preparedClaudeEvents.listener.release(preparedClaudeEvents.subscription)
            }
        }
        let selectedAgent = session.selectedAgent
        let runtimePermission = dependencies.providerRuntimePermissionResolver(selectedAgent, session.permissionProfile)
        let workspacePath: String?
        do {
            workspacePath = try dependencies.workspacePathProvider(session)
        } catch {
            let message = Self.providerStartupFailureMessage(for: error)
            // The rejected submission will start no turn, so its estimate is not left for another.
            if let submissionID {
                session.removeQueuedUserInputTokenEstimates(forSubmissions: [submissionID])
            }
            await failAcceptedStartBeforeProvider(session: session, message: message, attachments: attachments)
            return selectedAgent == .codexExec ? .failed(message: message) : nil
        }

        if selectedAgent == .codexExec {
            return await codexRunner.startRun(
                tabID: tabID,
                session: session,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                fallbackContext: codexFallbackContext
            )
        }

        let acpRunRequest = Self.makeACPRunRequest(
            session: session,
            workspacePath: workspacePath,
            attachments: attachments,
            runtimePermission: runtimePermission
        )

        let windowID = dependencies.windowID
        let mcpServerEnabler = dependencies.mcpServerEnabler
        let connectionPolicyInstaller = dependencies.connectionPolicyInstaller
        let expectedPIDPolicyArmer = dependencies.expectedPIDPolicyArmer
        let taskLabelKind = session.mcpControlContext?.taskLabelKind
        let allowsAgentExternalControlTools = session.mcpControlContext != nil && session.parentSessionID == nil
        let makeLease: (_ runID: UUID) -> MCPBootstrapLease = { runID in
            self.dependencies.bindPendingOracleReviewContext(tabID, runID)
            let leaseSpec = MCPBootstrapLeaseSpec.agentMode(
                tabID: tabID,
                runID: runID,
                gateID: UUID(),
                windowID: windowID,
                agent: selectedAgent,
                taskLabelKind: taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools
            )
            return MCPBootstrapLease(
                spec: leaseSpec,
                mcpServerEnabler: mcpServerEnabler,
                policyInstaller: MCPBootstrapLease.agentModePolicyInstaller(connectionPolicyInstaller),
                expectedPIDPolicyArmer: expectedPIDPolicyArmer
            )
        }
        if selectedAgent.usesClaudeNativeRuntime {
            claudeEventsTransferred = true
            let started = await claudeRunner.startRun(
                tabID: tabID,
                session: session,
                initialUserMessage: initialUserMessage,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                submissionID: submissionID,
                preparedEvents: preparedClaudeEvents,
                makeLease: makeLease
            )
            guard started else {
                // The runner sent no message. The start fails before provider dispatch and its
                // ticket resolves as rejected, because a `nil` outcome resolves it as accepted.
                let message = ClaudeAgentModeCoordinator.eventsUnavailableMessage
                if let submissionID {
                    session.removeQueuedUserInputTokenEstimates(forSubmissions: [submissionID])
                }
                await failAcceptedStartBeforeProvider(session: session, message: message, attachments: attachments)
                return .preDispatchRejected(message: message)
            }
            return nil
        }
        if let acpRunRequest {
            await acpRunner.startRun(
                tabID: tabID,
                session: session,
                initialUserMessage: initialUserMessage,
                initialMessageForRun: initialMessageForRun,
                attachments: attachments,
                runRequest: acpRunRequest,
                submissionID: submissionID,
                makeLease: makeLease
            )
            return nil
        }
        await headlessRunner.startRun(
            tabID: tabID,
            session: session,
            initialUserMessage: initialUserMessage,
            initialMessageForRun: initialMessageForRun,
            attachments: attachments,
            submissionID: submissionID,
            makeLease: makeLease
        )
        return nil
    }

    /// Adopts a turn Claude Code started by itself, waiting in `listener`'s handoff, as a new run
    /// attempt on the session's process run.
    ///
    /// It first waits, holding no admission, until earlier attempts have published, so the queued
    /// follow-up a predecessor's terminal admits keeps priority. It then takes the session's startup
    /// admission and moves that ticket through the phases a host start uses, so admission refuses a
    /// competing start and Stop can withdraw it.
    ///
    /// Returns true when an attempt adopted the turn, another start will take it from the handoff,
    /// or the work stopped without adoption (Stop, retirement, or a failure being reported). Returns
    /// false when no run can own the turn and the coordinator must stop that work.
    func adoptClaudeProviderTurn(
        session: AgentTabSession,
        listener: ClaudeControllerEventListener,
        turnID: UUID,
        prepareEpoch: (AgentRunStartupTicket) async -> Bool
    ) async -> Bool {
        func turnStillWaits() -> Bool {
            !Task.isCancelled
                && listener.isCurrent()
                && listener.pendingProviderTurnID == turnID
                && listener.subscription == nil
                && listener.runtimeFailure == nil
        }
        await listener.awaitTerminalPublication()
        if let previous = session.lastTerminalCommitRevision {
            await terminalCommitBarrier.awaitTerminalPublication(
                for: previous.ownership,
                lifecycle: session.runLifecycle
            )
        }
        // An MCP run's epoch follows its predecessor's only once that result is published.
        if session.mcpControlContext != nil, session.lastTerminalCommitRevision != nil {
            guard case .accepted = session.lastTerminalPublicationResult else { return false }
        }
        guard turnStillWaits(), !session.terminalCommitInProgress else { return true }
        // A start that holds admission takes the turn when it reserves the inbox.
        guard session.activeRunOwnership == nil,
              let ticket = session.admitStartIfFree(submissionID: nil)
        else { return true }
        ticket.cancellationTerminalAnchor = .none
        ticket.markPreparing()
        let epochPrepared = await prepareEpoch(ticket)
        guard epochPrepared,
              session.isStartupTicketCurrent(ticket),
              turnStillWaits(),
              !session.runState.isActive,
              session.activeRunOwnership == nil
        else {
            return await settleRefusedProviderAdoption(ticket, session: session, listener: listener)
        }
        ticket.markDispatching()
        guard claudeRunner.adoptProviderTurn(session: session, listener: listener, turnID: turnID) else {
            return await settleRefusedProviderAdoption(ticket, session: session, listener: listener)
        }
        ticket.resolve(.accepted)
        return true
    }

    /// Settles an adoption that took admission but can't begin its attempt. Returns what
    /// `adoptClaudeProviderTurn` returns: false leaves stopping the work and reporting the refusal
    /// to the coordinator.
    private func settleRefusedProviderAdoption(
        _ ticket: AgentRunStartupTicket,
        session: AgentTabSession,
        listener: ClaudeControllerEventListener
    ) async -> Bool {
        // Stop cancelled the ticket and withdrew the turn itself.
        if ticket.phase == .cancelled {
            return true
        }
        guard session.isStartupTicketCurrent(ticket) else {
            ticket.resolve(.superseded)
            return false
        }
        guard session.mcpControlContext?.preparedEpoch != nil else {
            ticket.resolve(.rejected)
            return false
        }
        // The MCP store already moved to the prepared epoch, so that epoch gets the refusal as its
        // failed result. The work stops first, so no other path reports the same failure.
        let message = listener.runtimeFailure ?? ClaudeAgentModeCoordinator.providerTurnRefusedMessage
        dependencies.claudeCoordinator.stopUnadoptedProviderWork(for: session, listener: listener)
        await failBeforeProviderStartup(session: session, message: message, terminalAnchor: .none)
        ticket.resolve(.rejected)
        return true
    }

    func pendingACPRetirementTask(for session: AgentTabSession) -> Task<Void, Never>? {
        acpRunner.pendingRetirementTask(for: session.tabID)
    }

    func beginACPRetirement(
        for session: AgentTabSession,
        expectedController: ACPAgentSessionController
    ) -> Task<Void, Never>? {
        acpRunner.beginRetirement(for: session, expectedController: expectedController)
    }

    /// Attempts to submit a prompt into an already-active ACP session.
    @discardableResult
    func submitActiveACPPromptIfSupported(
        session: AgentTabSession,
        messageForRun: String,
        attachments: [AgentImageAttachment],
        targetRunID: UUID?,
        targetRunAttemptID: UUID?,
        targetController: ACPAgentSessionController,
        takeSteers: @MainActor () -> Bool
    ) async -> Bool {
        let selectedAgent = session.selectedAgent
        let selectedModelString = session.selectedModelRaw == AgentModel.defaultModel.rawValue
            ? nil
            : session.selectedModelRaw
        let runtimePermission = dependencies.providerRuntimePermissionResolver(selectedAgent, session.permissionProfile)
        guard selectedAgent.acpProviderID != nil,
              session.runState == .running,
              attachments.isEmpty,
              session.runID == targetRunID,
              session.activeRunAttemptID == targetRunAttemptID,
              session.acpController === targetController
        else {
            steeringDebugLog("[AgentRunSteeringWake] ACP active submit guard rejected agent=\(selectedAgent.rawValue) state=\(session.runState.rawValue) attachments=\(attachments.count) runID=\(String(describing: session.runID)) targetRunID=\(String(describing: targetRunID)) attempt=\(String(describing: session.activeRunAttemptID)) targetAttempt=\(String(describing: targetRunAttemptID)) hasController=\(session.acpController != nil) controllerMatches=\(session.acpController === targetController)")
            return false
        }
        let workspacePath: String?
        do {
            workspacePath = try dependencies.workspacePathProvider(session)
        } catch {
            let message = Self.providerStartupFailureMessage(for: error)
            await failBeforeProviderStartup(session: session, message: message)
            return false
        }
        guard let runRequest = Self.makeACPRunRequest(
            session: session,
            workspacePath: workspacePath,
            attachments: attachments,
            runtimePermission: runtimePermission
        ) else {
            steeringDebugLog("[AgentRunSteeringWake] ACP active submit guard rejected agent=\(selectedAgent.rawValue): not an ACP provider")
            return false
        }
        let sent = await acpRunner.submitActivePrompt(
            session: session,
            messageForRun: messageForRun,
            attachments: attachments,
            runRequest: runRequest,
            targetRunID: targetRunID,
            targetRunAttemptID: targetRunAttemptID,
            targetController: targetController,
            takeSteers: takeSteers
        )
        steeringDebugLog("[AgentRunSteeringWake] ACP active submit runner returned sent=\(sent) agent=\(selectedAgent.rawValue) model=\(selectedModelString ?? "default") runID=\(String(describing: targetRunID)) attempt=\(String(describing: targetRunAttemptID))")
        return sent
    }

    static func makeACPRunRequest(
        session: AgentTabSession,
        workspacePath: String?,
        attachments: [AgentImageAttachment],
        runtimePermission: AgentProviderRuntimePermissionBinding
    ) -> ACPRunRequest? {
        let selectedAgent = session.selectedAgent
        guard selectedAgent.acpProviderID != nil else { return nil }
        let selectedModelString = session.selectedModelRaw == AgentModel.defaultModel.rawValue
            ? nil
            : session.selectedModelRaw
        return ACPRunRequest(
            agentKind: selectedAgent,
            modelString: selectedModelString,
            workspacePath: workspacePath,
            resumeSessionID: session.providerSessionID,
            attachments: attachments,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            sessionModeID: runtimePermission.acpSessionModeID,
            autoApproveAllToolPermissions: runtimePermission.autoApproveAllACPToolPermissions,
            // Resolve pins for whichever ACP provider is selected, not Cursor alone: OpenCode
            // effort pins ride this same path, and narrowing it to `.cursor` silently drops them.
            modelParameterSelections: selectedAgent.acpProviderID.map { providerID in
                ACPModelParameterResolver.effectiveSelections(
                    providerID: providerID,
                    selectedModelRaw: session.selectedModelRaw,
                    persistedSelections: session.acpModelParameterSelections
                )
            } ?? []
        )
    }

    @discardableResult
    func submitQueuedACPSteeringIfSupported(session: AgentTabSession) async -> Bool {
        guard session.selectedAgent.acpProviderID != nil,
              session.runState == .running
        else {
            return false
        }

        // If a flush task is already draining the queue, just return — it will
        // pick up the newly appended instruction on its next loop iteration.
        guard session.acpSteeringFlushTask == nil else {
            steeringDebugLog("[AgentRunSteeringWake] ACP flush already active tab=\(session.tabID) queue=\(session.pendingACPSteeringInstructions.count)")
            return true
        }
        guard !session.pendingACPSteeringInstructions.isEmpty,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              let controller = session.acpController else { return false }

        let tabID = session.tabID
        steeringDebugLog("[AgentRunSteeringWake] ACP flush start tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
        session.acpSteeringFlushTask = Task { [weak self, weak session, controller] in
            guard let self, let session else { return }
            defer {
                session.acpSteeringFlushTask = nil
                if session.runState == .running,
                   session.selectedAgent.acpProviderID != nil,
                   !session.pendingACPSteeringInstructions.isEmpty
                {
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = await self.submitQueuedACPSteeringIfSupported(session: session)
                    }
                }
            }

            while true {
                guard isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller) else {
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt before MCP idle wait"
                    )
                    return
                }
                guard !session.pendingACPSteeringInstructions.isEmpty else { return }

                if let first = session.pendingACPSteeringInstructions.first,
                   first.targetRunID != runID || first.targetRunAttemptID != runAttemptID
                {
                    requeueLeadingACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        while: { $0.targetRunID != runID || $0.targetRunAttemptID != runAttemptID },
                        reason: "queued ACP steering target no longer matches active run"
                    )
                    continue
                }

                // Protect the current turn before the MCP idle wait. ACP providers can
                // complete the original prompt while we are waiting for RepoPrompt tools
                // to drain; that terminal must be treated as superseded once steering has
                // been accepted into the serialized ACP queue, otherwise the run finalizes
                // before we can send the interrupt+prompt.
                let supersedingBaseline = session.pendingSupersedingTurnCompletions
                session.pendingSupersedingTurnCompletions += 1
                let releaseSupersedingProtectionIfUnused = {
                    if session.pendingSupersedingTurnCompletions > supersedingBaseline {
                        session.pendingSupersedingTurnCompletions -= 1
                    }
                }

                // Wait for all active MCP tool executions to finish before interrupting.
                steeringDebugLog("[AgentRunSteeringWake] ACP flush waiting MCP idle tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                do {
                    try await dependencies.awaitNoActiveMCPTools(runID)
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle returned tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                } catch {
                    releaseSupersedingProtectionIfUnused()
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle cancelled tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) error=\(error)")
                    requeueAllQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        reason: "ACP steering MCP idle wait was cancelled"
                    )
                    return
                }

                guard isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller),
                      !session.pendingACPSteeringInstructions.isEmpty
                else {
                    releaseSupersedingProtectionIfUnused()
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt after MCP idle wait"
                    )
                    return
                }

                let steeringBatch = Array(session.pendingACPSteeringInstructions.prefix(while: {
                    $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID
                }))
                guard !steeringBatch.isEmpty else { continue }
                // The steers stay queued until right before the write, so whatever ends the run meanwhile
                // returns them with the rest of the queue. Then they can't be taken, and aren't written.
                var tookSteers = false
                @MainActor func takeSteers() -> Bool {
                    tookSteers = session.pendingACPSteeringInstructions.starts(with: steeringBatch) { $0.id == $1.id }
                    if tookSteers {
                        session.pendingACPSteeringInstructions.removeFirst(steeringBatch.count)
                    }
                    return tookSteers
                }

                let providerTextForSend = coalescedACPProviderText(for: steeringBatch)
                let dequeuedUserInputTokens = steeringBatch.compactMap { steering in
                    steering.message.optimisticUserItemID.flatMap(session.takeQueuedUserInputTokenEstimate(forSubmission:))
                }
                let steeringUserInputTokens = dequeuedUserInputTokens.count == steeringBatch.count
                    ? dequeuedUserInputTokens.map(\.tokens).reduce(0, +)
                    : hooks.usage.estimateRuntimeTokens(providerTextForSend)
                hooks.usage.addUserInputTokensToActiveNonCodexTurn(steeringUserInputTokens, session)

                let augmentedSteeringText = await hooks.providerInput.augmentUserMessageForProviderSend(
                    providerTextForSend,
                    steeringBatch.flatMap(\.message.attachments),
                    steeringBatch.flatMap(\.message.taggedFileAttachments),
                    session
                )
                let sent = await submitActiveACPPromptIfSupported(
                    session: session,
                    messageForRun: augmentedSteeringText,
                    attachments: steeringBatch.flatMap(\.message.attachments),
                    targetRunID: runID,
                    targetRunAttemptID: runAttemptID,
                    targetController: controller,
                    takeSteers: takeSteers
                )
                hooks.providerInput.recordPendingHandoffSendOutcome(session, sent)
                if sent {
                    await hooks.continuation.signalMCPInstructionDelivered(session)
                    // The steers' own turn failed or was stopped, which ends the run. Another pass would
                    // take that end for the one of a turn it interrupts, and the run would never end.
                    guard await controller.hasReusableSession else {
                        requeueQueuedACPSteeringAsFollowUp(
                            tabID: tabID,
                            session: session,
                            matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                            reason: "the ACP steering turn didn't complete"
                        )
                        return
                    }
                }
                if !sent {
                    releaseSupersedingProtectionIfUnused()
                    // Steers that went back meanwhile stay out of the queue.
                    if tookSteers || takeSteers() {
                        session.pendingACPSteeringInstructions.insert(contentsOf: steeringBatch, at: 0)
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: dequeuedUserInputTokens, at: 0)
                    }
                    requeueAllQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        reason: "ACP interrupt+prompt send returned false"
                    )
                    return
                }
            }
        }

        return true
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

    /// Settles an accepted start that was rejected before any provider runner took it: an
    /// unavailable agent, a failed tab binding, or an unresolvable workspace. The rejection
    /// becomes the start's failed terminal result instead of a return value nobody publishes.
    /// Codex restores the start's attachments to the composer through a reservation, as its
    /// runner does; other providers keep deleting them.
    func failAcceptedStartBeforeProvider(
        session: AgentTabSession,
        message: String,
        attachments: [AgentImageAttachment]
    ) async {
        returnWaitingMessages(session: session)
        let attachmentReservationID = session.selectedAgent == .codexExec
            ? hooks.attachments.reserveAttachmentsForTurn(attachments, session)
            : nil
        await failBeforeProviderStartup(
            session: session,
            message: message,
            attachmentReservationID: attachmentReservationID
        )
    }

    private func failBeforeProviderStartup(
        session: AgentTabSession,
        message: String,
        attachmentReservationID: UUID? = nil,
        terminalAnchor: AgentRunTerminalCommitBarrier.TerminalAnchor = .automatic
    ) async {
        // A start nobody claimed yet settles under its own reserved run identity, so the failure
        // cannot land on the previous run's ID.
        let ownership: AgentRunOwnership = if let activeOwnership = session.activeRunOwnership {
            activeOwnership
        } else if let ticket = session.unresolvedStartupTicket, ticket.ownership == nil {
            session.beginRunAttemptForUnclaimedStartup(ticket, source: "runService.startupFailure")
        } else {
            session.beginRunAttempt(source: "runService.startupFailure")
        }
        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: session.runID,
            terminalState: .failed,
            source: "runService.startupFailure",
            errorText: message,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: session.selectedAgent == .codexExec ? .restoreToPending : .deleteFiles,
            finalizeNonCodexUsage: session.selectedAgent != .codexExec,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            terminalAnchor: terminalAnchor,
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            prepareProviderState: {
                session.provider = nil
                return nil
            }
        ))
    }

    private func isCurrentACPSteeringAttempt(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController
    ) -> Bool {
        session.runState == .running
            && session.selectedAgent.acpProviderID != nil
            && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
            && session.acpController === controller
    }

    private func requeueQueuedACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        matching shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String
    ) {
        let instructions = session.pendingACPSteeringInstructions.filter(shouldRequeue)
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeAll(where: shouldRequeue)
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason)
    }

    private func requeueLeadingACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        while shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String
    ) {
        let instructions = Array(session.pendingACPSteeringInstructions.prefix(while: shouldRequeue))
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeFirst(instructions.count)
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason)
    }

    private func requeueAllQueuedACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        reason: String
    ) {
        let instructions = session.pendingACPSteeringInstructions
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeAll()
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason)
    }

    #if DEBUG
        func test_setACPRetirementHooks(
            retirementWillShutDown: (@MainActor (_ tabID: UUID) async -> Void)?,
            startWillAwaitRetirement: (@MainActor (_ tabID: UUID) -> Void)?
        ) {
            acpRunner.test_retirementWillShutDown = retirementWillShutDown
            acpRunner.test_startWillAwaitRetirement = startWillAwaitRetirement
        }

        func test_setACPIdleTimerOutcomeObserver(
            _ observer: (@MainActor (_ tabID: UUID, _ outcome: ACPIntegratedAgentModeRunner.IdleTimerOutcome) -> Void)?
        ) {
            acpRunner.test_idleTimerOutcomeObserver = observer
        }

        func test_requeueAllQueuedACPSteeringAsFollowUp(session: AgentTabSession) {
            requeueAllQueuedACPSteeringAsFollowUp(tabID: session.tabID, session: session, reason: "test")
        }
    #endif

    private func coalescedACPProviderText(
        for instructions: [AgentTabSession.ACPSteeringInstruction]
    ) -> String {
        let steeringTexts = instructions
            .map { $0.providerText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !steeringTexts.isEmpty else { return "" }

        var seenInterruptedTexts = Set<String>()
        let steeringTextSet = Set(steeringTexts)
        let interruptedTexts = instructions.compactMap { instruction -> String? in
            guard let text = instruction.interruptedPromptProviderText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty,
                  !steeringTextSet.contains(text),
                  seenInterruptedTexts.insert(text).inserted
            else {
                return nil
            }
            return text
        }

        guard !interruptedTexts.isEmpty || steeringTexts.count > 1 else {
            return steeringTexts[0]
        }

        let interruptedSection = interruptedTexts.isEmpty ? "" : """
        <interrupted_user_messages>
        \(interruptedTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </interrupted_user_messages>

        """
        let steeringSection = """
        <steering_messages>
        \(steeringTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </steering_messages>
        """

        return """
        \(interruptedSection)\(steeringSection)

        The active ACP prompt was cancelled so this steering could be delivered. Treat the interrupted user messages, if any, followed by the steering messages above as the latest user messages in chronological order.
        """
    }

    private func requeueACPSteeringAsFollowUp(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        reason: String
    ) {
        let messages = instructions.map(\.message)
        // One follow-up turn delivers all of the coalesced instructions, so it takes all of their
        // estimates.
        let submissionIDs = messages.compactMap(\.optimisticUserItemID)
        if let target = submissionIDs.first {
            session.mergeQueuedUserInputTokenEstimates(of: submissionIDs, into: target)
        }
        queueACPFollowUp(
            .init(text: coalescedACPProviderText(for: instructions), messages: messages),
            session: session
        )
    }

    /// Queues the ACP steer `id`, which its run didn't take, as a follow-up of its own.
    func requeueRefusedACPSteer(id: UUID, session: AgentTabSession) {
        guard let index = session.pendingACPSteeringInstructions.firstIndex(where: { $0.id == id }) else { return }
        let steer = session.pendingACPSteeringInstructions.remove(at: index)
        queueACPFollowUp(.init(text: steer.providerText, messages: [steer.message]), session: session)
    }

    private func queueACPFollowUp(_ followUp: AgentQueuedInstruction, session: AgentTabSession) {
        let canStart = session.runState == .completed && session.acpController != nil
        // Without a run that can deliver it, or after Stop cancelled the flush that held it, the
        // follow-up would run on its own behind some later run.
        guard !Task.isCancelled, canStart || session.runState.isActive else {
            returnUnsentMessages(followUp.messages, session: session, reason: .runEnded)
            return
        }
        if canStart {
            session.mcpFollowUpRunPending = true
            hooks.continuation.startFollowUpRun(session, followUp, nil)
            return
        }
        session.pendingInstructions.insert(followUp, at: 0)
        session.isDirty = true
        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
    }

    /// Protects the outstanding Claude turns the head steer is about to interrupt. The interrupt
    /// fails the turn it stops, so that outcome must not become the attempt's. The flush has already
    /// checked that the attempt and queue head are current. Only newly protected turns increase the
    /// count.
    private func protectClaudeTurnsForHeadSteer(session: AgentTabSession) {
        let claimableTurnIDs = session.claudeExpectedTurnIDs.subtracting(session.claudeSupersedingProtectedTurnIDs)
        // Provider turns read after the attempt's own work began are protected already. The steer
        // records them too, so releasing it hands them back to the attempt.
        let liveSuccessorTurnIDs = session.claudeLiveSuccessorTurnIDs.intersection(session.claudeExpectedTurnIDs)
        guard !claimableTurnIDs.isEmpty || !liveSuccessorTurnIDs.isEmpty else { return }

        session.claudeSupersedingProtectedTurnIDs.formUnion(claimableTurnIDs)
        session.pendingClaudeSteeringInstructions[0].supersedingProtectedTurnIDs
            .formUnion(claimableTurnIDs.union(liveSuccessorTurnIDs))
        session.pendingSupersedingTurnCompletions += claimableTurnIDs.count
    }

    /// Steering runs while the run is running or waiting for an approval. A steer on the interrupt
    /// path cancels that approval; one written during the reply leaves it open.
    private static func claudeSteeringRunState(_ runState: AgentSessionRunState) -> Bool {
        runState == .running || runState == .waitingForApproval
    }

    /// Hands the turns unsent steering protected back to the current attempt, and tells its
    /// consumer, which can then settle on them. Steering aimed at another attempt changes nothing.
    private func releaseUnconsumedClaudeSupersedingProtection(
        for instructions: [AgentTabSession.ClaudeSteeringInstruction],
        session: AgentTabSession
    ) {
        let currentInstructions = instructions.filter { $0.targetRunAttemptID == session.activeRunAttemptID }
        guard !currentInstructions.isEmpty else { return }
        let liveSuccessorTurnIDs = session.claudeLiveSuccessorTurnIDs
            .intersection(session.claudeExpectedTurnIDs)
            .intersection(session.claudeSupersedingProtectedTurnIDs)
        let protectedTurnIDs = Set(currentInstructions.flatMap(\.supersedingProtectedTurnIDs))
            .union(liveSuccessorTurnIDs)
        guard !protectedTurnIDs.isEmpty else { return }
        dependencies.claudeCoordinator.notifySteeringSettlement(session: session, protectedIDs: protectedTurnIDs)

        let unconsumedTurnIDs = protectedTurnIDs
            .intersection(session.claudeExpectedTurnIDs)
            .intersection(session.claudeSupersedingProtectedTurnIDs)
        guard !unconsumedTurnIDs.isEmpty else { return }

        session.claudeSupersedingProtectedTurnIDs.subtract(unconsumedTurnIDs)
        session.pendingSupersedingTurnCompletions = max(
            0,
            session.pendingSupersedingTurnCompletions - unconsumedTurnIDs.count
        )
    }

    private func awaitClaudeChildAgentRunWaitScopesDrained(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        timeoutSeconds: TimeInterval? = nil
    ) async -> Bool {
        let timeoutSeconds = timeoutSeconds ?? dependencies.childAgentRunWaitDrainTimeoutSeconds
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(timeoutSeconds * 1000)))
        while dependencies.activeAgentRunWaitQuery(runID) {
            guard isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID) else {
                return false
            }
            guard ContinuousClock.now < deadline else {
                steeringDebugLog("[AgentRunSteeringWake] Claude flush child agent_run wait drain timed out tab=\(session.tabID) runID=\(runID) attempt=\(runAttemptID)")
                return false
            }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return false
            }
        }
        await Task.yield()
        return true
    }

    /// How the flush's wait to send a steer ended.
    private enum ClaudeSteeringDeliveryWait {
        case ready(ClaudeAgentModeCoordinator.SteerDelivery)
        /// The steer can't be sent now: `reason` for its sender, and the error row's text for a
        /// steer typed in the app.
        case refused(ClaudeUnsentSteerReason, composerMessage: String)
        /// The attempt ended or waits for an answer, or the flush was cancelled.
        case attemptUnavailable
        /// `claudeSteeringDeliveryTimeoutSeconds` passed while the wait still needed `missing`.
        case timedOut(missing: Missing)

        enum Missing: String {
            case registeredTurn
            case steeringSupport
        }
    }

    /// Waits until the attempt's first message is registered and the attached process has reported
    /// how it takes a steer, then returns the delivery to use. It checks for the registered turn
    /// first, because no process is attached until the first message's send starts one, and
    /// `steeringDelivery(for:)` reads a missing process as the end of that turn's process. Both
    /// parts share one limit.
    private func awaitClaudeSteeringDelivery(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async -> ClaudeSteeringDeliveryWait {
        let timeoutSeconds = dependencies.claudeSteeringDeliveryTimeoutSeconds
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(timeoutSeconds * 1000)))
        while true {
            guard !Task.isCancelled,
                  isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID)
            else {
                return .attemptUnavailable
            }
            let missing: ClaudeSteeringDeliveryWait.Missing
            if !session.claudeAttemptHasRegisteredTurn {
                missing = .registeredTurn
            } else {
                let readiness = await dependencies.claudeCoordinator.steeringDelivery(for: session)
                // A Stop or the attempt's end during the probe already returned the steer, so no
                // result of the probe is reported.
                guard !Task.isCancelled,
                      isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID)
                else {
                    return .attemptUnavailable
                }
                switch readiness {
                case let .ready(delivery):
                    return .ready(delivery)
                case .refused:
                    return .refused(.targetLost, composerMessage: ClaudeAgentModeCoordinator.steerTargetLostMessage)
                case .blockedByEarlierSteer:
                    return .refused(
                        .blockedByEarlierSteer,
                        composerMessage: ClaudeAgentModeCoordinator.steerBlockedByEarlierSteerMessage
                    )
                case .wait:
                    missing = .steeringSupport
                }
            }
            guard ContinuousClock.now < deadline else {
                return .timedOut(missing: missing)
            }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return .attemptUnavailable
            }
        }
    }

    /// Tells the user and the log that steers went back unsent because their delivery wasn't known
    /// in time. The run goes on with the message it was answering and ends on that outcome.
    private func reportClaudeSteeringDeliveryTimeout(
        returned: [AgentQueuedInstruction.Message],
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        missing: ClaudeSteeringDeliveryWait.Missing
    ) {
        let timeoutSeconds = dependencies.claudeSteeringDeliveryTimeoutSeconds
        Self.claudeSteeringLogger.error(
            "Claude steer returned unsent after \(timeoutSeconds)s tab=\(session.tabID.uuidString, privacy: .public) runID=\(runID.uuidString, privacy: .public) attempt=\(runAttemptID.uuidString, privacy: .public) waitingFor=\(missing.rawValue, privacy: .public) runState=\(session.runState.rawValue, privacy: .public)"
        )
        appendClaudeSteeringError(
            Self.claudeSteeringDeliveryTimeoutMessage,
            reason: .timedOut,
            returned: returned,
            session: session
        )
    }

    /// Adds one error row saying why `returned` went back unsent. `composerMessage` says the text is
    /// back in the message box, so it's used when one of them was typed in the app. Steers that
    /// went nowhere, because the tab shows another conversation now, get no row. When the failure
    /// also ends the attempt (`endsAttempt`), the row is the run's reason, so a failed send gives its
    /// own message for every sender, and an `agent_run` caller reads the note beside it.
    private func appendClaudeSteeringError(
        _ composerMessage: String,
        reason: ClaudeUnsentSteerReason,
        returned: [AgentQueuedInstruction.Message],
        session: AgentTabSession,
        endsAttempt: Bool = false
    ) {
        guard !returned.isEmpty else { return }
        let message: String = if endsAttempt, case let .sendFailed(failure) = reason {
            failure
        } else {
            returned.contains { !$0.isFromAgentRun } ? composerMessage : reason.agentRunNote
        }
        appendClaudeSteerErrorRow(message, session: session, endsAttempt: endsAttempt)
    }

    /// Adds an error row about a steer that wasn't sent. When the attempt goes on, the session
    /// records the row, so the row isn't taken for the reason the run fails later.
    private func appendClaudeSteerErrorRow(_ message: String, session: AgentTabSession, endsAttempt: Bool) {
        let item = AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(item)
        if !endsAttempt {
            session.claudeUnsentSteerErrorItemIDs.insert(item.id)
        }
        session.isDirty = true
        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
    }

    /// Settles the Claude steering of attempt `attemptID` right before its terminal commit, so the
    /// result the commit publishes says what happened to every steer. `agent_run` keeps returning
    /// that result, so nothing learned later can correct it.
    ///
    /// The queued steers return unsent. A flush still running for the attempt may have staged the
    /// pending handoff for a steer it hasn't written, so the next message carries the handoff
    /// instead. That flush is cancelled and its record cleared, so the next attempt's steers get a
    /// flush of their own. A cancelled flush writes nothing any more, because its send checks for
    /// that right before the write. So the steer it was sending returns with the queue, ahead of
    /// it, if the write hasn't begun. If it has, Claude Code may have the steer: it isn't returned
    /// here, and an `agent_run` caller is told that its delivery isn't known.
    ///
    /// With `returnsFollowUps`, for an end that starts no follow-up, the rest of the session's queued
    /// messages return in the same restoration, so all of them keep the order they were sent in.
    ///
    /// Does nothing while another attempt is active.
    func settleClaudeSteeringBeforeTerminalCommit(
        session: AgentTabSession,
        attemptID: UUID?,
        returnsFollowUps: Bool
    ) {
        guard session.activeRunAttemptID == attemptID else { return }
        if let flush = session.claudeSteeringFlush, flush.attemptID == attemptID {
            hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
            flush.task.cancel()
            session.claudeSteeringFlush = nil
        }
        let beingSent = session.claudeSteersBeingSent.values.first { $0.steering.targetRunAttemptID == attemptID }
        if let beingSent, !beingSent.inputWasAttempted {
            session.claudeSteersBeingSent[beingSent.steering.id] = nil
            session.pendingClaudeSteeringInstructions.insert(beingSent.steering, at: 0)
        }
        let steers = takeQueuedClaudeSteers(session: session)
        let returned = returnsFollowUps
            ? returnQueuedMessages(session: session, with: steers)
            : returnUnsentMessages(steers, session: session, reason: .runEnded)
        if let beingSent {
            session.claudeSteersBeingSent[beingSent.steering.id]?
                .typedMessagesReturnedFirst = returned.filter { !$0.isFromAgentRun }
        }
        if let beingSent, beingSent.inputWasAttempted {
            addAgentRunNote(Self.uncertainAgentRunSteerNote, about: [beingSent.steering.message], session: session)
        }
    }

    /// Adds `note` for the callers of the `agent_run` messages among `messages`, unless a newer
    /// attempt than the one a steer was meant for has begun, or the session shows another
    /// conversation. The session doesn't have to be live: the run of a removed tab still publishes a
    /// result.
    private func addAgentRunNote(
        _ note: String,
        about messages: [AgentQueuedInstruction.Message],
        session: AgentTabSession
    ) {
        let latestAttemptID = session.activeRunAttemptID ?? session.lastTerminalCommitRevision?.ownership.attemptID
        guard messages.contains(where: {
            $0.isFromAgentRun
                && ($0.targetRunAttemptID == nil || $0.targetRunAttemptID == latestAttemptID)
                && $0.binding == session.persistentSessionBindingIdentity
        }) else { return }
        session.addUndeliveredAgentRunNote(note)
    }

    /// Returns the queued steers unsent when no flush is running to send them, because a queued
    /// steer keeps its attempt from ending. `reason` is nil when the caller tells the sender itself.
    private func returnClaudeSteersWithoutFlush(session: AgentTabSession, reason: ClaudeUnsentSteerReason?) {
        guard session.claudeSteeringFlush == nil, !session.pendingClaudeSteeringInstructions.isEmpty else { return }
        returnQueuedClaudeSteers(session: session, reason: reason)
        dependencies.claudeCoordinator.recheckSteeringSettlement(session: session)
    }

    /// Starts the session's one flush for its queued steers. Returns false when steering isn't
    /// possible now. The queued steers then go back unsent, because no flush would send them. When
    /// `callerReportsRefusal` is set, the caller tells the sender about that refusal, so the steers
    /// carry no `agent_run` note.
    @discardableResult
    func submitQueuedClaudeSteeringIfSupported(
        session: AgentTabSession,
        callerReportsRefusal: Bool = false
    ) async -> Bool {
        let tabID = session.tabID
        let refusalReason: ClaudeUnsentSteerReason? = callerReportsRefusal ? nil : .runEnded
        guard session.selectedAgent.usesClaudeNativeRuntime,
              Self.claudeSteeringRunState(session.runState)
        else {
            returnClaudeSteersWithoutFlush(session: session, reason: refusalReason)
            return false
        }

        // If a flush task is already draining the queue, just return — it will
        // pick up the newly appended instruction on its next loop iteration.
        guard session.claudeSteeringFlush == nil else {
            steeringDebugLog("[AgentRunSteeringWake] Claude flush already active tab=\(session.tabID) queue=\(session.pendingClaudeSteeringInstructions.count)")
            return true
        }

        guard !session.pendingClaudeSteeringInstructions.isEmpty,
              let runID = session.runID,
              let ownership = session.activeRunOwnership
        else {
            returnClaudeSteersWithoutFlush(session: session, reason: refusalReason)
            return false
        }
        let runAttemptID = ownership.attemptID
        let matchesAttempt: (AgentTabSession.ClaudeSteeringInstruction) -> Bool = {
            $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID
        }

        steeringDebugLog("[AgentRunSteeringWake] Claude flush start tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
        let flushID = UUID()
        let task = Task { [weak self, weak session] in
            guard let self, let session else { return }
            // Why the attempt takes no steer any more: it's over, or it waits for an answer. Whatever
            // cancels the flush is ending the run, which can still count as active at that point.
            @MainActor func attemptUnavailableReason() -> ClaudeUnsentSteerReason {
                !Task.isCancelled
                    && session.activeRunAttemptID == runAttemptID
                    && session.runState.isActive ? .runAwaitsInput : .runEnded
            }
            // Steers queued since for a later attempt belong to that attempt's flush.
            @MainActor @discardableResult
            func returnAttemptSteers(
                _ reason: ClaudeUnsentSteerReason
            ) -> [AgentQueuedInstruction.Message] {
                returnQueuedClaudeSteers(session: session, reason: reason, matching: matchesAttempt)
            }
            defer {
                // A newer flush owns the record when Stop cleared this one's.
                if session.claudeSteeringFlush?.id == flushID {
                    session.claudeSteeringFlush = nil
                }
                // Steers queued since this flush last looked need a flush of their own, or their
                // text back when none can start. A cancelled flush leaves the queue to whoever
                // cancelled it.
                if !Task.isCancelled,
                   session.claudeSteeringFlush == nil,
                   !session.pendingClaudeSteeringInstructions.isEmpty
                {
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = await self.submitQueuedClaudeSteeringIfSupported(session: session)
                    }
                }
                // The attempt couldn't settle while this flush ran, so it checks again now.
                if session.activeRunOwnership == ownership {
                    self.dependencies.claudeCoordinator.recheckSteeringSettlement(session: session)
                }
            }

            while true {
                guard isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID) else {
                    returnAttemptSteers(attemptUnavailableReason())
                    return
                }
                guard let head = session.pendingClaudeSteeringInstructions.first else { return }

                if !matchesAttempt(head) {
                    returnLeadingQueuedClaudeSteers(session: session, while: { !matchesAttempt($0) })
                    continue
                }
                // After each suspension: the flush wasn't cancelled, its attempt is current, and
                // the steer is still first. Whoever took the head out of the queue returned it, and
                // the loop's next pass returns the rest when the attempt ended or the flush was
                // cancelled.
                @MainActor func flushOwnsHead() -> Bool {
                    !Task.isCancelled
                        && isCurrentClaudeSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID)
                        && session.pendingClaudeSteeringInstructions.first?.id == head.id
                }

                let delivery: ClaudeAgentModeCoordinator.SteerDelivery
                switch await awaitClaudeSteeringDelivery(session: session, runID: runID, runAttemptID: runAttemptID) {
                case let .ready(chosen):
                    delivery = chosen
                case let .refused(reason, composerMessage):
                    // The steers return with one error row, no process is started for them, and the
                    // attempt ends on its own outcome.
                    appendClaudeSteeringError(
                        composerMessage,
                        reason: reason,
                        returned: returnAttemptSteers(reason),
                        session: session
                    )
                    return
                case .attemptUnavailable:
                    returnAttemptSteers(attemptUnavailableReason())
                    return
                case let .timedOut(missing):
                    // The flush wrote nothing. The steers behind this one would wait on the same
                    // process, so they return with it in order.
                    reportClaudeSteeringDeliveryTimeout(
                        returned: returnAttemptSteers(.timedOut),
                        session: session,
                        runID: runID,
                        runAttemptID: runAttemptID,
                        missing: missing
                    )
                    return
                }
                guard flushOwnsHead() else { continue }

                // Only the interrupt path stops the running turn, so only it protects that turn and
                // waits for RepoPrompt's tools first. A steer written during the reply joins it.
                if delivery == .interrupting {
                    protectClaudeTurnsForHeadSteer(session: session)
                    guard await awaitClaudeSteeringInterruptSafety(
                        session: session,
                        runID: runID,
                        runAttemptID: runAttemptID
                    ) else {
                        let attemptTakesSteers = !Task.isCancelled && isCurrentClaudeSteeringAttempt(
                            session: session,
                            runID: runID,
                            runAttemptID: runAttemptID
                        )
                        returnAttemptSteers(attemptTakesSteers ? .notInterrupted : attemptUnavailableReason())
                        return
                    }
                    guard flushOwnsHead() else { continue }
                }

                // The text is prepared while the steer is still queued, so a Stop meanwhile
                // returns it with the rest of the queue.
                let augmentedSteeringText = await hooks.providerInput.augmentUserMessageForProviderSend(
                    head.providerText,
                    head.message.attachments,
                    head.message.taggedFileAttachments,
                    session
                )
                guard flushOwnsHead() else {
                    // Whoever took the head put back a handoff staged by then. Preparing the text
                    // may have staged it since, and nothing was sent, so the next message carries
                    // it. A handoff another message staged meanwhile stays with that message.
                    if session.pendingHandoff.isStaged(in: augmentedSteeringText) {
                        hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                    }
                    continue
                }

                // `head` was copied before the protection claim, so the send uses the queued
                // instruction.
                let steering = session.pendingClaudeSteeringInstructions.removeFirst()
                steeringDebugLog("[AgentRunSteeringWake] Claude flush dequeued steering id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) remaining=\(session.pendingClaudeSteeringInstructions.count)")
                session.claudeSteersBeingSent[steering.id] = .init(steering: steering)
                // The steer's estimate leaves the queue with it, whether it's sent or comes back. It
                // joins the turn's total only once sent, because a result that arrives during the
                // send saves the total, and a refused steer couldn't be taken out again.
                let steeringTokens = steering.message.optimisticUserItemID
                    .flatMap(session.takeQueuedUserInputTokenEstimate(forSubmission:))?.tokens ?? 0
                let inputAttemptChanged: @MainActor (Bool) -> Void = {
                    session.claudeSteersBeingSent[steering.id]?.inputWasAttempted = $0
                }
                // A restart for changed launch settings replaces this process. If the restart fails,
                // the new one stays attached and nothing runs the attempt's work.
                let controllerBeforeSend = session.claudeController
                let intent = ClaudeAgentModeCoordinator.NativeSessionIntent.runAttempt(ownership: ownership, runID: runID)
                let sendOutcome: ClaudeAgentModeCoordinator.NativeSendOutcome
                switch delivery {
                case let .duringReply(target):
                    steeringDebugLog("[AgentRunSteeringWake] Claude flush sending native steer during the reply id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID)")
                    sendOutcome = await dependencies.claudeCoordinator.deliverSteerDuringReply(
                        session: session,
                        text: augmentedSteeringText,
                        target: target,
                        intent: intent,
                        inputAttemptChanged: inputAttemptChanged
                    )
                case .interrupting:
                    steeringDebugLog("[AgentRunSteeringWake] Claude flush sending native interrupt id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID)")
                    sendOutcome = await dependencies.claudeCoordinator.sendClaudeNativeMessage(
                        session: session,
                        text: augmentedSteeringText,
                        attachments: [],
                        intent: intent,
                        isSteerForRunningAttempt: true,
                        inputAttemptChanged: inputAttemptChanged
                    )
                }
                steeringDebugLog("[AgentRunSteeringWake] Claude flush send completed id=\(steering.id) tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) outcome=\(String(describing: sendOutcome))")
                // The end of the run already returned a steer whose write hadn't begun.
                guard let sent = session.claudeSteersBeingSent.removeValue(forKey: steering.id) else { return }
                let inputWasAttempted = sent.inputWasAttempted
                // Why the steer wasn't sent, and the error row's text for a steer typed in the app.
                let unsent: (reason: ClaudeUnsentSteerReason, composerMessage: String)
                switch sendOutcome {
                case .sent:
                    hooks.usage.addUserInputTokensToActiveNonCodexTurn(steeringTokens, session)
                    await hooks.continuation.signalMCPInstructionDelivered(session)
                    continue
                case let .failed(message):
                    unsent = (.sendFailed(message), message)
                case .targetLost:
                    unsent = (.targetLost, ClaudeAgentModeCoordinator.steerTargetLostMessage)
                case .superseded:
                    // The run ended once the write had begun, and nothing was written after all.
                    // Whatever ended the attempt put back the handoff, which a newer message may
                    // carry by now. The published result already said that this steer's delivery
                    // isn't known, so its caller gets no second note. When the tab was removed, the
                    // send returns before the end of the run has settled the steer, and the note is
                    // still missing.
                    let isSettled = sent.typedMessagesReturnedFirst != nil
                    if !inputWasAttempted {
                        returnUnsentMessages(
                            [steering.message],
                            session: session,
                            reason: isSettled ? nil : .runEnded,
                            afterTyped: sent.typedMessagesReturnedFirst ?? []
                        )
                    } else if !isSettled {
                        addAgentRunNote(Self.uncertainAgentRunSteerNote, about: [steering.message], session: session)
                    }
                    return
                }
                // A teardown cancelled this flush and ends the run itself. The send reports that as
                // a failure of its own, which isn't why the steer comes back.
                if Task.isCancelled, !inputWasAttempted {
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                    session.pendingClaudeSteeringInstructions.insert(steering, at: 0)
                    returnAttemptSteers(.runEnded)
                    return
                }

                // The attempt ends instead of settling on the protected work when Claude Code may
                // have the steer, so an answer can't be told from the work's, or when the process
                // the work ran in is no longer the attached one.
                let endsAttempt = inputWasAttempted || session.claudeController !== controllerBeforeSend
                if endsAttempt, session.activeRunOwnership == ownership {
                    dependencies.claudeCoordinator.notifySteeringSettlement(
                        session: session,
                        protectedIDs: steering.supersedingProtectedTurnIDs,
                        endsAttempt: true
                    )
                }
                // The next message carries the handoff again, because its delivery ID makes a
                // repeat safe.
                hooks.providerInput.recordPendingHandoffSendOutcome(session, false)
                // Only a steer that wasn't written comes back with the queue. Claude Code may have
                // one whose write failed, and sending it again could deliver it twice. The
                // coordinator deliberately leaves the live run state and ownership untouched; the
                // owner event loop settles later.
                if !inputWasAttempted {
                    var restoredSteering = steering
                    if endsAttempt {
                        // Returning the steer must not release the protected work as answered.
                        restoredSteering.supersedingProtectedTurnIDs.removeAll()
                    }
                    session.pendingClaudeSteeringInstructions.insert(restoredSteering, at: 0)
                }
                let returned = returnQueuedClaudeSteers(session: session, reason: unsent.reason)
                if inputWasAttempted {
                    // The attempt fails on this row, whoever sent the steer.
                    appendClaudeSteerErrorRow(unsent.composerMessage, session: session, endsAttempt: true)
                } else {
                    appendClaudeSteeringError(
                        unsent.composerMessage,
                        reason: unsent.reason,
                        returned: returned,
                        session: session,
                        endsAttempt: endsAttempt
                    )
                }
                return
            }
        }
        session.claudeSteeringFlush = .init(id: flushID, attemptID: runAttemptID, task: task)

        return true
    }

    /// Waits, before an interrupt, for RepoPrompt's MCP tools and the run's child `agent_run`
    /// waits to finish. Returns false when the flush has to stop.
    private func awaitClaudeSteeringInterruptSafety(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async -> Bool {
        steeringDebugLog("[AgentRunSteeringWake] Claude flush waiting MCP idle tab=\(session.tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
        do {
            try await dependencies.awaitNoActiveMCPTools(runID)
            steeringDebugLog("[AgentRunSteeringWake] Claude flush MCP idle returned tab=\(session.tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingClaudeSteeringInstructions.count)")
        } catch {
            steeringDebugLog("[AgentRunSteeringWake] Claude flush MCP idle cancelled tab=\(session.tabID) runID=\(runID) attempt=\(runAttemptID) error=\(error)")
            return false
        }

        // `agent_run` / `agent_explore` control tools are intentionally excluded from
        // ordinary active MCP tool tracking. Before a Claude native interrupt, also
        // wait briefly for parent-owned child-agent wait scopes to drain after the
        // upstream steering wake has had a chance to return `interrupted_by_steering`.
        guard await awaitClaudeChildAgentRunWaitScopesDrained(
            session: session,
            runID: runID,
            runAttemptID: runAttemptID
        ) else {
            return false
        }

        // Claude Code handles steering as interrupt + queue/send follow-up prompt.
        // Keep the local MCP-idle and child-agent wait-scope gates above, but do not
        // block the queue on a stream-derived provider tool_result ack parity signal here.
        return true
    }

    private func isCurrentClaudeSteeringAttempt(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) -> Bool {
        Self.claudeSteeringRunState(session.runState)
            && session.selectedAgent.usesClaudeNativeRuntime
            && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
    }

    /// Takes the queued steers `shouldTake` picks out of the queue and hands the turns they
    /// protected back to the attempt.
    private func takeQueuedClaudeSteers(
        session: AgentTabSession,
        matching shouldTake: (AgentTabSession.ClaudeSteeringInstruction) -> Bool = { _ in true }
    ) -> [AgentQueuedInstruction.Message] {
        let steers = session.pendingClaudeSteeringInstructions.filter(shouldTake)
        releaseUnconsumedClaudeSupersedingProtection(for: steers, session: session)
        session.pendingClaudeSteeringInstructions.removeAll(where: shouldTake)
        return steers.map(\.message)
    }

    /// Returns the queued steers `shouldReturn` picks unsent. Returns the messages that went back.
    @discardableResult
    private func returnQueuedClaudeSteers(
        session: AgentTabSession,
        reason: ClaudeUnsentSteerReason?,
        matching shouldReturn: (AgentTabSession.ClaudeSteeringInstruction) -> Bool = { _ in true }
    ) -> [AgentQueuedInstruction.Message] {
        let steers = takeQueuedClaudeSteers(session: session, matching: shouldReturn)
        return returnUnsentMessages(steers, session: session, reason: reason)
    }

    /// Returns only the leading steers of earlier attempts, so newer queued steers stay for a new
    /// flush.
    private func returnLeadingQueuedClaudeSteers(
        session: AgentTabSession,
        while shouldReturn: (AgentTabSession.ClaudeSteeringInstruction) -> Bool
    ) {
        let steers = Array(session.pendingClaudeSteeringInstructions.prefix(while: shouldReturn))
        guard !steers.isEmpty else { return }
        session.pendingClaudeSteeringInstructions.removeFirst(steers.count)
        releaseUnconsumedClaudeSupersedingProtection(for: steers, session: session)
        returnUnsentMessages(steers.map(\.message), session: session, reason: .runEnded)
    }

    /// Returns every queued follow-up and ACP steer, together with `claudeSteers`, because nothing
    /// will start or send them any more. Returns the messages that went back.
    @discardableResult
    func returnQueuedMessages(
        session: AgentTabSession,
        with claudeSteers: [AgentQueuedInstruction.Message] = []
    ) -> [AgentQueuedInstruction.Message] {
        let acpSteers = session.pendingACPSteeringInstructions.map(\.message)
        let followUps = session.pendingInstructions.flatMap(\.messages)
        session.pendingACPSteeringInstructions.removeAll()
        session.pendingInstructions.removeAll()
        // The flag was raised for these follow-ups. A start that owns it, or a newer start's
        // ticket, keeps it for itself.
        if !followUps.isEmpty, session.mcpPendingStartOwner == nil, session.unresolvedStartupTicket == nil {
            session.mcpFollowUpRunPending = false
        }
        return returnUnsentMessages(claudeSteers + acpSteers + followUps, session: session, reason: .runEnded)
    }

    /// Returns steers and follow-ups that weren't sent. The caller leaves out a Claude steer whose
    /// write was attempted, because Claude Code may have read it, and releases protection itself.
    ///
    /// A message goes back only while `session` is its tab's live session and shows the conversation
    /// it was sent in; otherwise the message box and the chat get nothing. A message typed in the app
    /// returns its text above anything typed since, with its images and tagged files, in one
    /// restoration for all of them. One that returns alone also brings back the workflow it was sent
    /// with. Several bring back none, because a workflow wraps the whole message. That counts the
    /// typed messages in `returnedFirst` too, which the same end of the run returned earlier. The
    /// message box can be cleared, so the chat keeps a copy of a typed message, marked as not sent.
    ///
    /// One sent through `agent_run` stays out of the message box, and `reason` becomes the note its
    /// caller reads. Either way its transcript row and token estimate go, so sending it again shows
    /// one row. Returns the messages that went back.
    @discardableResult
    func returnUnsentMessages(
        _ messages: [AgentQueuedInstruction.Message],
        session: AgentTabSession,
        reason: ClaudeUnsentSteerReason?,
        afterTyped returnedFirst: [AgentQueuedInstruction.Message] = []
    ) -> [AgentQueuedInstruction.Message] {
        if let reason {
            addAgentRunNote(reason.agentRunNote, about: messages, session: session)
        }
        // Steers and follow-ups wait in separate queues, so their rows tell which was sent first.
        func row(of message: AgentQueuedInstruction.Message) -> Int {
            session.items.lastIndex { $0.id == message.optimisticUserItemID } ?? -1
        }
        let returned = messages
            .filter { hooks.queuedWorkRecovery.isCurrentSessionBinding(session, $0.binding) }
            .sorted { row(of: $0) < row(of: $1) }
        guard !returned.isEmpty else { return [] }

        let typed = returned.filter { !$0.isFromAgentRun }
        // Each text comes back as it was typed; one that is only whitespace adds nothing.
        let draftText = typed
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        var images: [AgentImageAttachment] = []
        var taggedFiles: [AgentTaggedFileAttachment] = []
        for message in typed {
            for image in message.attachments where !images.contains(where: { $0.id == image.id }) {
                images.append(image)
            }
            for file in message.taggedFileAttachments
                where !taggedFiles.contains(where: { $0.relativePath == file.relativePath })
            {
                taggedFiles.append(file)
            }
        }
        if !typed.isEmpty, returnedFirst.count == 1, let restored = returnedFirst[0].workflowSelection,
           session.selectedWorkflow == restored.workflow,
           session.userWorkflowSelectionMutationGeneration == restored.mutationGeneration
        {
            session.selectedWorkflow = nil
        }
        if !draftText.isEmpty || !images.isEmpty || !taggedFiles.isEmpty {
            hooks.queuedWorkRecovery.restoreUnsentSubmissions(
                session,
                draftText,
                images,
                taggedFiles,
                returnedFirst.isEmpty && typed.count == 1 ? typed[0].workflowSelection : nil,
                "Restored messages that weren't sent"
            )
        }

        let itemIDs = returned.compactMap(\.optimisticUserItemID)
        session.removeQueuedUserInputTokenEstimates(forSubmissions: itemIDs)
        for itemID in itemIDs {
            // A transcript rebuild keeps a turn that no row belongs to any more, so the message's
            // request goes first. Only this caller may do that, because no agent got the message.
            // Codex can have accepted a message whose row it removes.
            hooks.queuedWorkRecovery.removeUnsentRequest(session, itemID)
            hooks.queuedWorkRecovery.removeUnsentUserItem(session, itemID)
        }
        for message in typed {
            session.appendItem(.unsentMessageNote(
                text: message.draftText,
                fileNames: message.attachments.map(\.displayName) + message.taggedFileAttachments.map(\.relativePath),
                sequenceIndex: session.nextSequenceIndex
            ))
        }

        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
        return returned
    }

    /// Returns the steers and follow-ups that no agent has yet, also the follow-up whose own start no
    /// runner has taken, because the run ends or the chat is dropped. Codex has queues of its own. A
    /// stop returns those around the end of the run, so only a drop returns them here.
    func returnWaitingMessages(session: AgentTabSession, beforeDrop: Bool = false) {
        if beforeDrop, session.selectedAgent == .codexExec {
            dependencies.codexCoordinator.returnMessagesBeforeDrop(session)
        }
        if let followUp = session.startupTicket?.takeFollowUp() {
            session.pendingInstructions.insert(followUp, at: 0)
        }
        // This also puts back a handoff the attempt's flush staged.
        settleClaudeSteeringBeforeTerminalCommit(
            session: session,
            attemptID: session.activeRunAttemptID,
            returnsFollowUps: true
        )
    }

    func cancelRun(
        tabID: UUID,
        session: AgentTabSession,
        intent: CancellationIntent = .userStop,
        completion: CancellationCompletion = .terminalPublished
    ) async {
        // A newly accepted start outranks the previous run's terminal revision: invalidating it
        // before any suspension blocks its dispatch and withdraws its queued work, and the
        // cancellation then settles that start rather than returning early.
        let cancelledStartup = session.invalidatePendingStartup(.cancelled)
        // Every cancellation returns what still waits, also when no run is left to settle.
        returnWaitingMessages(session: session)
        // Work Claude Code started by itself that no attempt owns yet is withdrawn and its process
        // stopped. Before its adoption takes admission no run exists, so nothing is committed: the
        // previous run keeps its result, and what was queued behind it has gone back already. An
        // adoption that took admission settles below as a cancelled start. The join also covers
        // provider work an earlier Stop withdrew, whose process may still be shutting down.
        let withdrawsProviderWork = dependencies.claudeCoordinator.hasPendingProviderAdoption(for: session)
        let providerTeardown = dependencies.claudeCoordinator.cancelPendingProviderAdoption(for: session)
        if withdrawsProviderWork, cancelledStartup == nil {
            hooks.bindingObservation.updateBindings(session)
            hooks.persistence.scheduleSave(session)
            await awaitExistingCancellationCompletion(
                session: session,
                revision: session.lastTerminalCommitRevision,
                completion: completion,
                providerTeardown: providerTeardown
            )
            return
        }
        if cancelledStartup == nil,
           session.selectedAgent.usesClaudeNativeRuntime,
           session.runState == .cancelled,
           session.activeRunOwnership == nil,
           session.lastTerminalCommitRevision == nil
        {
            // An earlier Stop withdrew provider work no run owned, and no run committed since. There
            // is no run to settle, so this Stop only joins that work's teardown.
            await awaitExistingCancellationCompletion(
                session: session,
                revision: nil,
                completion: completion,
                providerTeardown: providerTeardown
            )
            return
        }
        if cancelledStartup == nil,
           session.runState.isTerminalForCommit,
           let revision = session.lastTerminalCommitRevision
        {
            await awaitExistingCancellationCompletion(
                session: session,
                revision: revision,
                completion: completion,
                providerTeardown: providerTeardown
            )
            return
        }
        hooks.interactions.cancelPendingQuestion(session)
        hooks.interactions.cancelPendingApproval(session)
        hooks.interactions.cancelPendingApplyEditsReview(session, "Run cancelled")
        hooks.interactions.cancelPendingWorktreeMergeReview(session, "Run cancelled")

        // Cancel steering flush tasks, including one of an earlier attempt, so they don't race with
        // cleanup.
        session.claudeSteeringFlush?.task.cancel()
        session.claudeSteeringFlush = nil
        session.acpSteeringFlushTask?.cancel()
        session.acpSteeringFlushTask = nil

        let hadPendingTokenQueue = !session.pendingNonCodexUserInputTokenQueue.isEmpty
        let hadActiveTurnAccumulator = session.activeNonCodexTurnTokenAccumulator != nil
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        session.clearClaudeTurnBookkeeping()
        if hadPendingTokenQueue || hadActiveTurnAccumulator {
            session.isDirty = true
        }

        // Cancel all active MCP tool executions for this run (all providers) before stopping providers.
        cancelToolsBeforeStoppingProvider(
            session: session,
            reason: intent.cancellationReason
        )

        let unclaimedStartupAnchor = session.activeRunOwnership == nil
            ? cancelledStartup?.cancellationTerminalAnchor
            : nil
        let ownership: AgentRunOwnership = if let activeOwnership = session.activeRunOwnership {
            activeOwnership
        } else if let cancelledStartup {
            session.beginRunAttemptForUnclaimedStartup(cancelledStartup, source: "runService.cancelPendingStartup")
        } else {
            session.beginRunAttempt(source: "runService.cancel")
        }
        let expectedRunID = session.runID
        let provider = session.provider
        let acpController = session.acpController
        let hasAttemptTerminalResources = session.runAttemptTerminalResources?.ownership == ownership
        let codexCancellationTarget = session.selectedAgent == .codexExec
            ? dependencies.codexCoordinator.captureCodexCancellationTarget(
                session,
                expectedRunID: expectedRunID
            )
            : nil
        session.agentTask?.cancel()

        if session.selectedAgent == .codexExec {
            dependencies.codexCoordinator.drainCodexTerminalBuffersForCancellation(session)
        }

        await terminalCommitBarrier.commit(.init(
            binding: hooks.bindTerminalSession(session),
            ownership: ownership,
            expectedRunID: expectedRunID,
            terminalState: .cancelled,
            source: "runService.cancel",
            completion: completion,
            attachmentDisposition: session.selectedAgent == .codexExec ? .restoreToPending : .deleteFiles,
            finalizeNonCodexUsage: session.selectedAgent != .codexExec,
            supportsFollowUp: false,
            notifyTurnComplete: false,
            terminalAnchor: unclaimedStartupAnchor ?? session.terminalAnchor(for: ownership),
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            providerBuffersAreDrained: { [dependencies] in
                session.selectedAgent != .codexExec
                    || dependencies.codexCoordinator.codexTerminalBuffersAreDrained(session)
            },
            prepareProviderState: { [dependencies] in
                if session.selectedAgent == .codexExec {
                    return dependencies.codexCoordinator.prepareCodexCancellationTeardown(
                        session,
                        expectedRunID: expectedRunID,
                        capturedTarget: codexCancellationTarget
                    )
                }
                if session.selectedAgent.usesClaudeNativeRuntime {
                    let oldController = dependencies.claudeCoordinator.prepareClaudeCancelSync(session)
                    session.provider = nil
                    return {
                        dependencies.claudeCoordinator.beginClaudeResumeTransferIfNeeded(
                            for: session,
                            oldController: oldController
                        )
                        await dependencies.claudeCoordinator.awaitPendingClaudeResumeTransferIfNeeded(for: session)
                    }
                }
                if let acpController {
                    if session.acpController === acpController {
                        session.acpController = nil
                    }
                    AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                    session.provider = nil
                    return {
                        await acpController.cancelPrompt()
                        await acpController.shutdown()
                    }
                }
                session.provider = nil
                // Barrier-validated: the terminal-commit barrier re-checked
                // expectedRunID synchronously before invoking this closure.
                AgentModeProcessRunIdentity.clearProcessRunID(for: session)
                guard let provider, !hasAttemptTerminalResources else { return nil }
                return { await provider.dispose() }
            }
        ))
        if completion == .terminalTeardownCompleted {
            await terminalCommitBarrier.awaitTerminalTeardown(
                for: ownership,
                lifecycle: session.runLifecycle
            )
            await providerTeardown?()
        }
    }

    private func awaitExistingCancellationCompletion(
        session: AgentTabSession,
        revision: AgentRunTerminalCommitRevision?,
        completion: CancellationCompletion,
        providerTeardown: (@MainActor () async -> Void)?
    ) async {
        if let revision {
            await terminalCommitBarrier.awaitTerminalPublication(
                for: revision.ownership,
                lifecycle: session.runLifecycle
            )
            if completion == .terminalTeardownCompleted {
                await terminalCommitBarrier.awaitTerminalTeardown(
                    for: revision.ownership,
                    lifecycle: session.runLifecycle
                )
            }
        }
        if completion == .terminalTeardownCompleted {
            await providerTeardown?()
        }
    }

    private func cancelToolsBeforeStoppingProvider(
        session: AgentTabSession,
        reason: String
    ) {
        guard let runID = session.runID else { return }
        dependencies.cancelMCPToolsForRun(runID, reason)
    }

    // MARK: - Provider Tool Stream Event Routing

    /// Routes a provider-stream tool event to the appropriate provider handler.
    /// Returns `true` when the event was consumed or suppressed, signaling
    /// `handleStreamResult` to skip its default tool processing.
    @discardableResult
    func handleProviderToolStreamEvent(
        _ result: AIStreamResult,
        session: AgentTabSession
    ) -> Bool {
        guard let event = AgentToolStreamEvent.from(result) else { return false }
        let agent = session.selectedAgent
        if agent.acpProviderID != nil {
            return acpRunner.handleToolStreamEvent(event, session: session)
        }
        if agent.usesClaudeNativeRuntime {
            return dependencies.claudeCoordinator.handleToolStreamEvent(event, session: session)
        }
        return false
    }
}
