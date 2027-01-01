import Foundation
import MCP
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
final class CodexAgentModeCoordinator: AgentModeRunInteractionStateObserving {
    typealias CodexControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ workspacePaths: CodexRuntimeWorkspacePaths,
        _ permissionProfile: AgentModeViewModel.AgentPermissionProfile,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        _ computerUseEnabled: Bool,
        _ capabilities: CodexCapabilitySettings
    ) -> any CodexSessionControlling

    typealias ConnectionPolicyInstaller = (
        _ clientName: String,
        _ windowID: Int,
        _ restrictedTools: Set<String>,
        _ oneShot: Bool,
        _ reason: String?,
        _ ttl: TimeInterval,
        _ tabID: UUID?,
        _ runID: UUID?,
        _ additionalTools: Set<String>?,
        _ purpose: MCPRunPurpose,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        _ allowsAgentExternalControlTools: Bool,
        _ requiresExpectedAgentPID: Bool
    ) async -> Void
    /// Confirms that the run's committed MCP route belongs to this controller's Codex process.
    typealias CodexRouteOwnerValidator = @MainActor (
        _ controller: any CodexSessionControlling,
        _ runID: UUID,
        _ windowID: Int,
        _ tabID: UUID
    ) async -> Bool
    typealias ActiveToolQuery = AgentModeViewModel.CodexActiveToolQuery
    typealias ActiveAgentRunWaitQuery = AgentModeViewModel.CodexAgentRunWaitQuery
    typealias ActiveAgentRunWaitDrain = AgentModeViewModel.CodexAgentRunWaitDrain
    typealias NativeToolLivenessState = AgentModeViewModel.CodexNativeToolLivenessState

    enum NativeSlashCommand: String, CaseIterable {
        case compact
        case goal
        case computerUse = "computer-use"

        var subtitle: String {
            switch self {
            case .compact:
                "Compact the active Codex thread context"
            case .goal:
                "Set or view the goal for a long-running Codex task"
            case .computerUse:
                "Guide Codex through a computer-use workflow"
            }
        }

        var behavior: NativeSlashCommandBehavior {
            switch self {
            case .compact, .goal:
                .controlPlane
            case .computerUse:
                .userTurnWrapper
            }
        }
    }

    enum NativeSlashCommandBehavior: Equatable {
        case controlPlane
        case userTurnWrapper
    }

    enum NativeSlashCommandExecutionResult: Equatable {
        case succeeded(String)
        case failed(String)
    }

    enum GoalSlashAction: Equatable {
        case show
        case clear
        case pause
        case resume
        case setObjective(String)
    }

    static let maxThreadGoalObjectiveCharacters = 4000

    static func goalSlashAction(from argumentsText: String) -> GoalSlashAction {
        let trimmed = argumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .show }
        switch trimmed.lowercased() {
        case "clear":
            return .clear
        case "pause":
            return .pause
        case "resume":
            return .resume
        default:
            return .setObjective(trimmed)
        }
    }

    static func goalObjectiveValidationMessage(_ objective: String) -> String? {
        let actual = objective.count
        guard actual > maxThreadGoalObjectiveCharacters else { return nil }
        return "Goal objective is too long: \(formattedCharacterCount(actual)) characters. Limit: \(formattedCharacterCount(maxThreadGoalObjectiveCharacters)) characters. Put longer instructions in a file and refer to that file in the goal, for example: /goal follow the instructions in docs/goal.md."
    }

    struct GoalObjectiveComposition: Equatable {
        let objective: String
    }

    enum GoalObjectiveCompositionResult: Equatable {
        case success(GoalObjectiveComposition)
        case failure(String)
    }

    static func composeGoalObjective(
        rawObjective: String,
        selectedWorkflow: AgentWorkflowDefinition?,
        includeBuiltInSessionCleanupGuidance: Bool
    ) -> GoalObjectiveCompositionResult {
        let rawObjective = rawObjective.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = goalObjectiveValidationMessage(rawObjective) {
            return .failure(message)
        }
        guard let selectedWorkflow else {
            return .success(GoalObjectiveComposition(objective: rawObjective))
        }

        let description = selectedWorkflow.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tooltip = selectedWorkflow.tooltipText?.trimmingCharacters(in: .whitespacesAndNewlines)
        var contextLines = [
            "User goal:",
            rawObjective,
            "",
            "RepoPrompt workflow context:",
            "Workflow: \(selectedWorkflow.displayName)"
        ]
        if let description, !description.isEmpty {
            contextLines.append("Description: \(description)")
        } else if let tooltip, !tooltip.isEmpty {
            contextLines.append("Description: \(tooltip)")
        }
        contextLines.append("Apply this workflow's intent while pursuing the Codex goal. This is goal context, not a separate user turn.")
        let contextBlock = contextLines.joined(separator: "\n")

        let instructionSourceCandidates = [
            selectedWorkflow.wrapUserText(
                rawObjective,
                includeBuiltInSessionCleanupGuidance: includeBuiltInSessionCleanupGuidance
            ),
            description,
            tooltip,
            selectedWorkflow.displayName
        ]
        let instructionSource = instructionSourceCandidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? selectedWorkflow.displayName
        let instructionsPrefix = "\n\nWorkflow instructions:\n"
        let fixedCount = contextBlock.count + instructionsPrefix.count
        guard fixedCount < maxThreadGoalObjectiveCharacters else {
            return .failure("Goal objective is too long to include the selected workflow context. Shorten the objective or clear the selected workflow before using /goal.")
        }
        let budget = maxThreadGoalObjectiveCharacters - fixedCount
        let instructionExcerpt: String
        if instructionSource.count <= budget {
            instructionExcerpt = instructionSource
        } else {
            let prefixLength = max(0, budget - 1)
            let prefix = instructionSource.prefix(prefixLength)
            instructionExcerpt = "\(prefix)…"
        }
        return .success(GoalObjectiveComposition(
            objective: contextBlock + instructionsPrefix + instructionExcerpt
        ))
    }

    private static func formattedCharacterCount(_ value: Int) -> String {
        let raw = String(value)
        var output = ""
        for (offset, character) in raw.reversed().enumerated() {
            if offset > 0, offset % 3 == 0 {
                output.append(",")
            }
            output.append(character)
        }
        return String(output.reversed())
    }

    typealias CodexTurnFallbackDecision = AgentTabSession.CodexFallbackReason

    /// What preparing a native controller produced: the controller to start the session on, which
    /// is not yet a ready session, or why preparation stopped.
    enum CodexControllerPreparation {
        case prepared(any CodexSessionControlling)
        case stopped(Stop)

        enum Stop {
            /// The run, attempt, or controller changed while preparation was suspended.
            case superseded
            /// A managed sign-out invalidated the session installation token.
            case managedSessionFenced
            /// The runtime workspace could not be resolved; the failing path already settled it.
            case workspaceResolutionFailed(CodexStartupFailure)

            @MainActor var readinessOutcome: CodexNativeReadinessOutcome {
                switch self {
                case .superseded: .superseded
                case .managedSessionFenced: .failed(CodexAgentModeCoordinator.managedSessionFencedStartupFailure)
                case let .workspaceResolutionFailed(failure): .failed(failure)
                }
            }
        }
    }

    enum NativeSendOutcome: Equatable {
        case sent
        case queuedFallback(queueID: UUID, reason: CodexTurnFallbackDecision)
        case preDispatchRejected(message: String)
        case stale(reason: String)
        case cancelled
        case failed(message: String)

        var didSend: Bool {
            switch self {
            case .sent, .queuedFallback:
                true
            case .preDispatchRejected, .stale, .cancelled, .failed:
                false
            }
        }
    }

    /// Why a Codex native session could not be made ready, with the phase that failed and the
    /// user-visible message that becomes the run's one transcript error.
    struct CodexStartupFailure: Equatable {
        enum Phase: String, Equatable {
            case preparation
            case windowCatalog
            case leaseAcquisition
            case nativeStart
            case nativeResume
            case threadIdentity
            case routingConfirmation
            case firstTurnDispatch

            var readinessDescription: String {
                switch self {
                case .preparation: "startup preparation"
                case .windowCatalog: "MCP window catalog readiness"
                case .leaseAcquisition: "MCP bootstrap lease acquisition"
                case .nativeStart: "native session start"
                case .nativeResume: "native session resume"
                case .threadIdentity: "thread binding"
                case .routingConfirmation: "MCP routing confirmation"
                case .firstTurnDispatch: "first-turn dispatch"
                }
            }
        }

        let phase: Phase
        let message: String
        /// Settled here so it is not re-derived from the message text; `nil` lets the terminal
        /// barrier classify it.
        let failureReason: AgentRunMCPSnapshot.FailureReason?
        /// The failing path already committed the run's failed terminal result, so a caller
        /// must add neither a second error nor a second settlement.
        var isSettled = false

        /// Maps a typed readiness failure onto the startup phase it interrupted. Known typed
        /// timeouts classify as `.timeout`; every other readiness failure is `.agentError`.
        @MainActor
        static func readiness(_ error: Error, phase: Phase) -> CodexStartupFailure {
            guard let readinessError = error as? MCPBootstrapReadinessError else {
                return CodexStartupFailure(
                    phase: phase,
                    message: "Codex startup failed during \(phase.readinessDescription): \(CodexAgentModeCoordinator.providerStartupFailureMessage(for: error))",
                    failureReason: .agentError
                )
            }
            switch readinessError {
            case let .windowCatalogRegistrationFailed(diagnostic):
                return CodexStartupFailure(
                    phase: phase,
                    message: "Codex startup failed during MCP window catalog registration: \(diagnostic)",
                    failureReason: .agentError
                )
            case let .applicationCatalogRegistrationFailed(diagnostic):
                return CodexStartupFailure(
                    phase: phase,
                    message: "Codex startup failed during MCP application catalog registration: \(diagnostic)",
                    failureReason: .agentError
                )
            case .expectedPIDPolicyArmingFailed:
                return CodexStartupFailure(
                    phase: phase,
                    message: "Codex startup failed: expected-PID routing policy could not be armed.",
                    failureReason: .agentError
                )
            case .routingTimeoutBeforeConnection:
                return CodexStartupFailure(
                    phase: .routingConfirmation,
                    message: "Codex startup failed: MCP routing timed out before a child connection was observed.",
                    failureReason: .timeout
                )
            case .routingTimeoutAfterConnection:
                return CodexStartupFailure(
                    phase: .routingConfirmation,
                    message: "Codex startup failed: MCP routing timed out after a child connection was observed but before routing was confirmed.",
                    failureReason: .timeout
                )
            case .routingUnavailable:
                return CodexStartupFailure(
                    phase: .routingConfirmation,
                    message: "Codex startup failed: MCP routing was not confirmed for this run.",
                    failureReason: .agentError
                )
            case .provisioningUnavailable, .catalogReadinessRejected, .windowDisabledDuringReadiness,
                 .supersededByExplicitWindowTransition, .readinessHostUnavailable, .leaseNoLongerUsable,
                 .bootstrapGateUnavailable:
                return CodexStartupFailure(
                    phase: phase,
                    message: "Codex startup failed during \(phase.readinessDescription): \(CodexAgentModeCoordinator.providerStartupFailureMessage(for: readinessError))",
                    failureReason: .agentError
                )
            }
        }

        /// A saved thread without an ID fails as a resume however the resume target was judged, and
        /// a binding response without a thread ID fails at thread identity, not at transport start.
        @MainActor
        static func nativeSession(_ error: Error, attemptedResume: Bool) -> CodexStartupFailure {
            switch error as? CodexSessionControllerError {
            case .invalidResumeReferenceMissingThreadID:
                CodexStartupFailure(
                    phase: .nativeResume,
                    message: "Codex native resume failed: the saved thread ID is missing.",
                    failureReason: .agentError
                )
            case let .threadBindingResponseMissingThreadID(request):
                CodexStartupFailure(
                    phase: .threadIdentity,
                    message: "Codex startup failed during thread binding: the \(request.rawValue) response named no thread.",
                    failureReason: .agentError
                )
            default:
                CodexStartupFailure(
                    phase: attemptedResume ? .nativeResume : .nativeStart,
                    message: "\(attemptedResume ? "Codex native resume failed:" : "Codex native start failed:") \(error.localizedDescription)",
                    failureReason: CodexAppServerClient.isTimeoutError(error) ? .timeout : .agentError
                )
            }
        }

        /// A start that was to open a saved conversation timed out, and nothing replaced the
        /// conversation. A request sent before `thread/resume`, such as `initialize`, fails before
        /// Codex opens the conversation, so its timeout isn't reported as a failed resume.
        /// `thread/turns/list` reads the resumed thread, so its timeout is.
        @MainActor
        static func resumeTimeout(_ error: Error, consecutiveTimeouts: Int) -> CodexStartupFailure {
            var request: String?
            if case let CodexAppServerClient.ClientError.requestFailed(failure) = error {
                let method = failure.method.trimmingCharacters(in: .whitespacesAndNewlines)
                // The client reports `<unknown>` for a timed-out request it has no record of.
                if !method.isEmpty, method != "<unknown>" {
                    request = method
                }
            }
            let failedOnTheThread = request == "thread/resume" || request == "thread/turns/list"
            let opening = failedOnTheThread ? "Codex native resume failed:" : "Codex startup failed:"
            let detail = request.map { "\($0): \(error.localizedDescription)" } ?? error.localizedDescription
            let guidance = consecutiveTimeouts >= 2
                ? "Codex has timed out repeatedly. Use Handoff to New Chat on a message to continue in a new chat, or try again later."
                : "Try again, or use Handoff to New Chat on a message to continue in a new chat."
            // `isTimeoutError` accepts any error whose text contains "timed out after". That text
            // can be long, so it is cut.
            return CodexStartupFailure(
                phase: failedOnTheThread ? .nativeResume : .nativeStart,
                message: "\(opening) \(String(detail.prefix(120))). No new thread was started, and the saved conversation is kept. \(guidance)",
                failureReason: .resumeTimedOut
            )
        }

        /// Whether a failed start leaves its controller unusable, so the controller is retired rather
        /// than reused for the next attempt. A binding response that named no thread came from an
        /// app-server process this controller started. A controller whose transport was lost ends in
        /// a terminal state and refuses every later start.
        static func retiresFailedController(_ error: Error) -> Bool {
            switch error {
            case CodexSessionControllerError.threadBindingResponseMissingThreadID,
                 CodexSessionControllerError.invalidLifecycleState,
                 CodexAppServerClient.ClientError.processNotRunning,
                 CodexAppServerClient.ClientError.processExited,
                 CodexAppServerClient.ClientError.transportWriteFailed,
                 CodexAppServerClient.ClientError.transportReadSetupFailed:
                true
            default:
                false
            }
        }
    }

    /// The result of making a tab's Codex native session ready for dispatch.
    enum CodexNativeReadinessOutcome {
        struct Ready {
            let controller: any CodexSessionControlling
            let controllerGeneration: UUID
            let processRunID: UUID?
            let threadID: String?
            let runAttemptID: UUID?
        }

        case ready(Ready)
        case failed(CodexStartupFailure)
        /// Startup was cancelled. It never implies that anything was dispatched.
        case cancelled
        /// The captured attempt, controller, or run changed underneath startup, so its result
        /// belongs to nobody still waiting on it.
        case superseded
        /// Another caller's startup holds the tab's startup claim and has not published its
        /// thread yet. This caller started and changed nothing.
        case startupInProgress

        var failure: CodexStartupFailure? {
            if case let .failed(failure) = self {
                return failure
            }
            return nil
        }
    }

    private struct CodexRecoveryAttemptKey: Hashable {
        let runID: UUID
        let runAttemptID: UUID
    }

    private enum CodexStallRecoveryReason: Equatable {
        case activeReattach
        case idle
        case probeFailure
    }

    private struct BufferedCodexTurnCompletion {
        let turnID: String
        let status: CodexNativeSessionController.TurnStatus
        let failure: CodexNativeSessionController.TurnFailure?
    }

    /// Holds one exact terminal event while a replacement controller restores the
    /// authoritative identity for the same run attempt from its thread snapshot.
    private struct CodexReattachReconciliation {
        let token: UUID
        let runID: UUID
        let runAttemptID: UUID
        let expectedTurnID: String
        let expectedTurnKind: AgentTabSession.CodexTurnKind
        var bufferedCompletion: BufferedCodexTurnCompletion?
    }

    /// A caller's exclusive use of a tab's Codex controller until its start is published or fails.
    private struct CodexStartupClaim {
        let sessionID: ObjectIdentifier
        let token: UUID
        /// The open run that the startup prepares a connection for, or nil when the startup's caller ends the
        /// run itself after a failure.
        let joinedRun: AgentRunOwnership?
        /// Ends a wait whose result only a run that is still open needs.
        var leaveWait: (() -> Void)?
    }

    private final class CodexControllerRetirementClaim {
        weak var controller: (any CodexSessionControlling)?

        init(controller: any CodexSessionControlling) {
            self.controller = controller
        }
    }

    private weak var viewModel: AgentModeViewModel?
    private var terminalCommitBarrier: AgentRunTerminalCommitBarrier?
    private var terminalSessionBinder: (@MainActor (AgentTabSession) -> AgentRunTerminalSessionBinding)?
    #if DEBUG
        private var testWorkspaceResolutionFailurePublicationGate: (@Sendable () async -> Void)?
        private var testReadySessionToolTrackingGate: (@Sendable () async -> Void)?
        /// Called when a controller preparation finds the tab's retirement still running, before it
        /// waits for it.
        var test_controllerPreparationWillAwaitRetirement: (@MainActor (_ tabID: UUID) -> Void)?
    #endif
    private var toolTrackingByTabID: [UUID: AgentToolTrackingController] = [:]
    private let windowID: Int
    private let runtimeWorkspacePathsProvider: (AgentTabSession) throws -> CodexRuntimeWorkspacePaths
    private let codexControllerFactory: CodexControllerFactory
    private let codexCapabilitiesForLaunch: (_ isMCPRelated: Bool) -> CodexCapabilitySettings
    private let connectionPolicyInstaller: ConnectionPolicyInstaller
    private let routeOwnerValidator: CodexRouteOwnerValidator
    private let shouldManageCodexTooling: Bool
    private let activeToolQuery: ActiveToolQuery
    private let activeAgentRunWaitQuery: ActiveAgentRunWaitQuery
    private var activeAgentRunWaitDrain: ActiveAgentRunWaitDrain
    private let authRecovery: any CodexManagedAuthRecovering
    private let codexHookApprovalSettings: any CodexHookApprovalSettingsProviding
    private var codexModelsSubscriptionTask: Task<Void, Never>?
    private let commandRunningStatusCoalesceDelayNanos: UInt64 = 75_000_000
    private let commandRunningLiveOutputCoalesceDelayNanos: UInt64 = 225_000_000
    private let assistantDeltaFlushDelayNanos: UInt64 = 75_000_000
    private let codexLeaseRoutingTimeoutMs: Int
    private let idleProviderShutdownMinutes: () -> Int
    private let codexIdleShutdownDelayNanosOverride: UInt64?
    private let codexStallWatchdogPollIntervalNanos: UInt64
    private let codexStallWatchdogProbeThreshold: TimeInterval
    private let codexStallWatchdogRecoveryThreshold: TimeInterval
    private static let maxMergedCommandRunningOutputCharacters: Int = 24000
    private let codexIdleShutdownTasksByTabID = PerKeyTaskStore<UUID>()
    private let codexStallWatchdogTasksByTabID = PerKeyTaskStore<UUID>()
    private let codexRecoveryProbeTimeout: TimeInterval
    private var codexRecoveryAttemptKeys: Set<CodexRecoveryAttemptKey> = []
    private var codexActiveReattachAttemptKeys: Set<CodexRecoveryAttemptKey> = []
    /// The watchdog that is recovering a run, by tab.
    private var codexWatchdogRecoveryTokensByTabID: [UUID: UUID] = [:]
    private var codexReattachReconciliationsByTabID: [UUID: CodexReattachReconciliation] = [:]
    /// The run attempts that used their one sign-in refresh, because a recovery changes the run ID. An
    /// idle `/goal` has no attempt and counts by its run ID.
    private var codexSignInRefreshedAttemptIDs: Set<UUID> = []
    private var codexSignInRecoveriesByTabID: [UUID: CodexSignInRecovery] = [:]
    private var pendingCodexThreadNameSyncByTabID: [UUID: PendingCodexThreadNameSync] = [:]
    private var codexThreadNameSyncTaskByTabID: [UUID: (generation: UUID, task: Task<Void, Never>)] = [:]
    private var codexControllerRetirementTaskByTabID: [UUID: (generation: UUID, task: Task<Void, Never>)] = [:]
    private var codexControllerRetirementClaims: [ObjectIdentifier: CodexControllerRetirementClaim] = [:]
    private var pendingCodexStartsByTabID: [UUID: PendingCodexStart] = [:]
    private var codexStartupClaimsByTabID: [UUID: CodexStartupClaim] = [:]
    /// By the controller that sent the request.
    private var codexUnansweredStarts: [ObjectIdentifier: CodexUnansweredStart] = [:]
    private var codexRecoveringTurnsByTabID: [UUID: CodexRecoveringTurn] = [:]

    private enum CodexRecoveryOutcome {
        case recovered
        case skipped
        case unrecoverable(String?)
    }

    /// What a sign-in recovery did for the run it belongs to.
    enum CodexSignInRecoveryEnd {
        /// The message went out again, and the run goes on or has completed.
        case resent
        /// The hook review that the message waited for was closed, or the run was stopped.
        case cancelled
        /// The run fails with this message.
        case failed(reason: String, message: String, failureReason: AgentRunMCPSnapshot.FailureReason? = nil)
        /// Nothing is left for this recovery to do: the run ended or was replaced, or a startup settles it.
        case notOurs
    }

    /// Leads the send of a message to the recovery that sends it again. Codex can answer the first request
    /// long after that recovery has ended.
    final class CodexSignInRetry {
        var recovery: Task<CodexSignInRecoveryEnd, Never>?
    }

    /// The one sign-in recovery of a run attempt. It has a task of its own, because replacing the
    /// controller cancels the event task that can have asked for it. Only what ends the run cancels it.
    private struct CodexSignInRecovery {
        let ownership: AgentRunOwnership
        let failedController: ObjectIdentifier
        let task: Task<CodexSignInRecoveryEnd, Never>
    }

    /// A `turn/start` for a new run that Codex hasn't answered yet. A watchdog that replaces the
    /// connection leaves its own task here, because the tab's current watchdog can belong to another
    /// recovery by the time the request returns.
    private final class CodexUnansweredStart {
        let ownership: AgentRunOwnership
        let runID: UUID?
        let threadID: String?
        let controllerGeneration: UUID
        /// Leads to a sign-in recovery that sends the message again. A resend has none of its own.
        let signInRetry: CodexSignInRetry?
        var replacement: Task<Void, Never>?

        @MainActor
        init?(_ session: AgentTabSession, signInRetry: CodexSignInRetry? = nil) {
            guard let ownership = session.activeRunOwnership else { return nil }
            self.ownership = ownership
            self.signInRetry = signInRetry
            runID = session.runID
            threadID = session.codexConversationID
            controllerGeneration = session.codexControllerGeneration
        }
    }

    /// The turn of a message that a watchdog looks for on a new connection. Until the watchdog has decided,
    /// no other turn may become the run's turn, because its completion would end the run.
    private struct CodexRecoveringTurn {
        let token: UUID
        let runAttemptID: UUID
        let threadID: String?
        /// Nil when the replaced connection never named the turn.
        let turnID: String?
        let isUnanswered: Bool

        /// A live turn has no ID until Codex names it.
        enum Match {
            case live(String?), settle(String?), unverified
        }

        @MainActor
        func match(_ snapshot: CodexNativeSessionController.ThreadSnapshot, reportedID: String?) -> Match {
            let ownID = turnID ?? reportedID
            let isFinished = ownID != nil && ownID == nonBlankTurnID(snapshot.latestTerminalTurnID)
            // The new connection can report the start of a turn after Codex took the snapshot.
            guard !isFinished, snapshot.hasActiveTurn || reportedID != nil else { return .settle(ownID) }
            let liveIDs = (snapshot.activeTurnIDs + [snapshot.currentTurnID, reportedID]).compactMap(nonBlankTurnID)
            // An idle thread can still list a turn that never finished. A page that leaves out older turns
            // can't show that the turn it names is the only one, so it proves only a turn with a known ID.
            let isNamedByThread = !liveIDs.isEmpty && snapshot.runtimeStatus.isActive
                && (turnID != nil || snapshot.hasCompleteTurnMetadata)
            guard snapshot.conversationID == threadID,
                  liveIDs.allSatisfy({ $0 == turnID ?? liveIDs.first }),
                  !isUnanswered || reportedID != nil || isNamedByThread
            else { return .unverified }
            return .live(liveIDs.first)
        }
    }

    /// What became of a start whose request returned after its run ended or its connection was replaced.
    private enum CodexStartDecision {
        case accepted
        case cancelled
        case failed
        /// The run or the chat belongs to somebody else now.
        case superseded
    }

    private enum CodexNativeSessionFallbackReason {
        case missingRollout
    }

    private enum LiveBashRunningApplyResult {
        case noChange
        case liveStateOnly
        case materializedTranscript

        var didChange: Bool {
            switch self {
            case .noChange:
                false
            case .liveStateOnly, .materializedTranscript:
                true
            }
        }

        mutating func merge(_ other: LiveBashRunningApplyResult) {
            switch (self, other) {
            case (.materializedTranscript, _), (_, .materializedTranscript):
                self = .materializedTranscript
            case (.liveStateOnly, _), (_, .liveStateOnly):
                self = .liveStateOnly
            case (.noChange, .noChange):
                self = .noChange
            }
        }
    }

    private struct CodexNativeSessionStartResult {
        let sessionRef: CodexNativeSessionController.SessionRef?
        let fallbackReason: CodexNativeSessionFallbackReason?
        let disposition: AgentModeViewModel.CodexNativeStartupDisposition?
    }

    /// A started thread is not the tab's saved conversation until this exact run's MCP route is
    /// confirmed. The record is process-local and never enters persistence.
    private struct PendingCodexStart {
        let result: CodexNativeSessionStartResult
        let preferenceGeneration: Int
        let sessionID: ObjectIdentifier
        let runID: UUID
        let runAttemptID: UUID?
        let controllerID: ObjectIdentifier
        let controllerGeneration: UUID
    }

    private struct PendingCodexThreadNameSync {
        let tabID: UUID
        let name: String
        let explicitThreadID: String?
        let source: String
        let controller: any CodexSessionControlling
    }

    private struct RunningBashProcessScanEntry {
        let index: Int
        let processID: String
    }

    private struct RunningBashProcessScan {
        let entries: [RunningBashProcessScanEntry]
        let processIDs: Set<String>
    }

    private let preferenceDefaults: UserDefaults

    init(
        windowID: Int,
        runtimeWorkspacePathsProvider: @escaping (AgentTabSession) throws -> CodexRuntimeWorkspacePaths,
        codexControllerFactory: @escaping CodexControllerFactory,
        connectionPolicyInstaller: @escaping ConnectionPolicyInstaller,
        routeOwnerValidator: @escaping CodexRouteOwnerValidator = { controller, runID, windowID, tabID in
            guard let processID = await controller.routingProcessID() else { return false }
            return await ServerNetworkManager.shared.isRunRouteAuthoritativelyCommitted(
                runID: runID,
                windowID: windowID,
                tabID: tabID,
                expectedAgentPID: processID
            )
        },
        shouldManageCodexTooling: Bool,
        codexCapabilitiesForLaunch: @escaping (_ isMCPRelated: Bool) -> CodexCapabilitySettings = { _ in .disabled },
        authRecovery: any CodexManagedAuthRecovering = CodexManagedAuthRecoveryService.shared,
        codexHookApprovalSettings: any CodexHookApprovalSettingsProviding,
        idleProviderShutdownMinutes: @escaping () -> Int,
        activeToolQuery: @escaping ActiveToolQuery = { _ in false },
        activeAgentRunWaitQuery: @escaping ActiveAgentRunWaitQuery = { _ in false },
        activeAgentRunWaitDrain: @escaping ActiveAgentRunWaitDrain = { _, _, _, _ in true },
        leaseRoutingTimeoutMs: Int = 10000,
        idleShutdownDelayNanosOverride: UInt64? = nil,
        stallWatchdogPollIntervalNanos: UInt64 = 5_000_000_000,
        stallWatchdogProbeThreshold: TimeInterval = 0,
        stallWatchdogRecoveryThreshold: TimeInterval = 0,
        recoveryProbeTimeout: TimeInterval = 2.0,
        preferenceDefaults: UserDefaults = .standard,
        initialLastUsedReasoningEffort: CodexReasoningEffort? = nil,
        initialLastUsedReasoningEffortsByModelSlug: [String: CodexReasoningEffort] = [:]
    ) {
        self.windowID = windowID
        self.runtimeWorkspacePathsProvider = runtimeWorkspacePathsProvider
        self.codexControllerFactory = codexControllerFactory
        self.codexCapabilitiesForLaunch = codexCapabilitiesForLaunch
        self.connectionPolicyInstaller = connectionPolicyInstaller
        self.routeOwnerValidator = routeOwnerValidator
        self.shouldManageCodexTooling = shouldManageCodexTooling
        self.authRecovery = authRecovery
        self.codexHookApprovalSettings = codexHookApprovalSettings
        self.idleProviderShutdownMinutes = idleProviderShutdownMinutes
        self.activeToolQuery = activeToolQuery
        self.activeAgentRunWaitQuery = activeAgentRunWaitQuery
        self.activeAgentRunWaitDrain = activeAgentRunWaitDrain
        codexLeaseRoutingTimeoutMs = max(500, leaseRoutingTimeoutMs)
        codexIdleShutdownDelayNanosOverride = idleShutdownDelayNanosOverride.map { max(1_000_000, $0) }
        codexStallWatchdogPollIntervalNanos = max(10_000_000, stallWatchdogPollIntervalNanos)
        let normalizedProbeThreshold = max(0, stallWatchdogProbeThreshold)
        let normalizedRecoveryThreshold = max(0, stallWatchdogRecoveryThreshold)
        if normalizedProbeThreshold == 0 || normalizedRecoveryThreshold == 0 {
            codexStallWatchdogProbeThreshold = 0
            codexStallWatchdogRecoveryThreshold = 0
        } else {
            codexStallWatchdogProbeThreshold = normalizedProbeThreshold
            codexStallWatchdogRecoveryThreshold = max(normalizedProbeThreshold, normalizedRecoveryThreshold)
        }
        codexRecoveryProbeTimeout = max(0.1, recoveryProbeTimeout)
        self.preferenceDefaults = preferenceDefaults
        lastUsedReasoningEffort = initialLastUsedReasoningEffort
        lastUsedReasoningEffortByModelSlug = initialLastUsedReasoningEffortsByModelSlug.reduce(into: [:]) { result, entry in
            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return }
            result[key] = entry.value
        }
    }

    func attach(viewModel: AgentModeViewModel) {
        self.viewModel = viewModel
    }

    func installTerminalCommitBarrier(
        _ barrier: AgentRunTerminalCommitBarrier,
        terminalSessionBinder: @escaping @MainActor (AgentTabSession) -> AgentRunTerminalSessionBinding
    ) {
        terminalCommitBarrier = barrier
        self.terminalSessionBinder = terminalSessionBinder
    }

    func setActiveAgentRunWaitDrain(_ drain: @escaping ActiveAgentRunWaitDrain) {
        activeAgentRunWaitDrain = drain
    }

    private func logCodex(_ message: @autoclosure () -> String) {
        AgentModeViewModel.logCodexDebug(message())
    }

    private func logCodexTranscriptOrdering(
        _ label: String,
        session: AgentTabSession,
        extra: String = ""
    ) {
        let lastDescription = session.items.last.map(Self.codexTranscriptItemDebugSummary) ?? "none"
        let extraSuffix = extra.isEmpty ? "" : " \(extra)"
        logCodex(
            "[AgentModeVM][CodexOrder] \(label) tab=\(session.tabID) nextSeq=\(session.nextSequenceIndex) items=\(session.items.count) pendingAssistantChars=\(session.pendingAssistantDelta.count) last=\(lastDescription)\(extraSuffix)"
        )
    }

    private static func codexTranscriptItemDebugSummary(_ item: AgentChatItem) -> String {
        let name = item.toolName ?? item.kind.rawValue
        let invocation = item.toolInvocationID?.uuidString ?? "nil"
        return "seq=\(item.sequenceIndex):\(item.kind.rawValue):\(name):inv=\(invocation):stream=\(item.isStreaming)"
    }

    private func resetCodexWatchdogState(_ session: AgentTabSession) {
        session.codexWatchdogState = .init()
    }

    private func recordCodexWatchdogProgress(
        for session: AgentTabSession,
        at timestamp: Date = Date()
    ) {
        session.codexWatchdogState.lastProgressAt = timestamp
        session.codexWatchdogState.progressGeneration &+= 1
        session.codexWatchdogState.suppressUntil = nil
        session.codexWatchdogState.lastAmbiguousProbeKind = nil
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = nil
        session.codexWatchdogState.ambiguousActiveProbeCount = 0
        guard session.runState.isActive else {
            return
        }
    }

    private func codexWatchdogReferenceDate(for session: AgentTabSession) -> Date {
        session.codexWatchdogState.lastProgressAt
            ?? session.codexLastEventAt
            ?? session.lastUserMessageAt
            ?? session.lastActivityAt
    }

    private func codexWatchdogAttemptRemainsCurrent(
        session: AgentTabSession,
        controller: any CodexSessionControlling,
        expectedRunID: UUID?,
        expectedRunAttemptID: UUID,
        expectedProgressGeneration: UInt64,
        checkpoint: String
    ) -> Bool {
        guard !Task.isCancelled,
              session.selectedAgent == .codexExec,
              session.runID == expectedRunID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.runState.isActive,
              session.codexWatchdogState.progressGeneration == expectedProgressGeneration,
              !hasPendingCodexInteraction(for: session),
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller)
        else {
            recordCodexWatchdogTransition(
                "probeSuperseded",
                session: session,
                fields: ["checkpoint": checkpoint]
            )
            return false
        }

        let hardToolReasons = hardLocalToolLivenessReasons(for: session)
        guard hardToolReasons.isEmpty else {
            recordCodexWatchdogProgress(for: session)
            recordCodexWatchdogTransition(
                "toolExempt",
                session: session,
                fields: [
                    "checkpoint": checkpoint,
                    "reasonCount": String(hardToolReasons.count)
                ]
            )
            logCodex(
                "[AgentModeVM][CodexWatchdog] suppressing watchdog at \(checkpoint) for tab \(session.tabID) because strong local tool liveness became active reasons=\(hardToolReasons.joined(separator: ","))"
            )
            return false
        }
        return true
    }

    private func shouldSuppressCodexWatchdog(
        for session: AgentTabSession,
        now: Date = Date()
    ) -> Bool {
        guard let suppressUntil = session.codexWatchdogState.suppressUntil else {
            return false
        }
        if now < suppressUntil {
            return true
        }
        session.codexWatchdogState.suppressUntil = nil
        return false
    }

    private func hasActiveRepoPromptTools(for session: AgentTabSession) -> Bool {
        guard let runID = session.runID else {
            return false
        }
        return activeToolQuery(runID)
    }

    private func hasActiveAgentRunWaits(for session: AgentTabSession) -> Bool {
        guard let runID = session.runID else {
            return false
        }
        return activeAgentRunWaitQuery(runID)
    }

    private func hasPendingCodexInteraction(for session: AgentTabSession) -> Bool {
        session.pendingApproval != nil
            || !session.queuedApprovalRequests.isEmpty
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || !session.queuedMCPElicitationRequests.isEmpty
            || session.pendingUserInputRequest != nil
            || !session.queuedUserInputRequests.isEmpty
            || session.runState == .waitingForApproval
    }

    @discardableResult
    private func clearCodexPendingInteractions(in session: AgentTabSession) -> Bool {
        let didClear = session.pendingApproval != nil
            || !session.queuedApprovalRequests.isEmpty
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || !session.queuedMCPElicitationRequests.isEmpty
            || session.pendingUserInputRequest != nil
            || !session.queuedUserInputRequests.isEmpty
        session.clearApprovalRequests()
        if session.hasActiveCodexHookGateOperation {
            session.resetCodexHookGateBinding()
        }
        session.pendingPermissionsRequest = nil
        session.pendingMCPElicitationRequest = nil
        session.queuedMCPElicitationRequests.removeAll()
        session.pendingUserInputRequest = nil
        session.queuedUserInputRequests.removeAll()
        return didClear
    }

    private func pendingCodexInteractionMatches(turnID: String, session: AgentTabSession) -> Bool {
        session.pendingApproval?.turnID == turnID
            || session.queuedApprovalRequests.contains { $0.turnID == turnID }
            || session.pendingPermissionsRequest?.turnID == turnID
            || session.pendingMCPElicitationRequest?.turnID == turnID
            || session.queuedMCPElicitationRequests.contains { $0.turnID == turnID }
            || session.pendingUserInputRequest?.turnID == turnID
            || session.queuedUserInputRequests.contains { $0.turnID == turnID }
    }

    private func clearStaleCodexPendingInteractionsForNewTurn(
        _ turnID: String?,
        session: AgentTabSession
    ) {
        // Hook approval is a controller-binding startup gate, not a turn-scoped
        // server request. A turnStarted event must never stale-match or clear it.
        guard !session.hasPendingCodexHookReviewWait,
              let turnID,
              hasPendingCodexInteraction(for: session),
              !pendingCodexInteractionMatches(turnID: turnID, session: session),
              clearCodexPendingInteractions(in: session) else { return }
        viewModel?.reconcileInteractiveRunState(session)
        viewModel?.publishMCPStateChange(for: session)
        handleRunInteractionStateChange(for: session, reason: .pendingQuestionCancelled)
        logCodex("[AgentModeVM][CodexUI] cleared stale pending Codex interactions for tab \(session.tabID) before new turn \(turnID)")
    }

    func isCodexHookApprovalStrictModeEnabled() -> Bool {
        codexHookApprovalSettings.codexHookApprovalStrictModeEnabled(
            workspaceID: viewModel?.activeWorkspaceIDForSessionIndexOwnership
        )
    }

    private struct CodexHookGateOperationAuthority {
        enum Scope {
            case initialDiscovery
            case review(requestID: UUID, gateGeneration: UInt64)
        }

        let attemptToken: UUID
        let scope: Scope
        let binding: AgentTabSession.CodexHookGateBindingIdentity

        init(
            attemptToken: UUID,
            scope: Scope,
            binding: AgentTabSession.CodexHookGateBindingIdentity
        ) {
            self.attemptToken = attemptToken
            self.scope = scope
            self.binding = binding
        }

        @MainActor
        func isCurrent(in session: AgentTabSession) -> Bool {
            guard session.codexHookGateAttemptToken == attemptToken,
                  let currentController = session.codexController,
                  ObjectIdentifier(currentController as AnyObject) == binding.controllerInstanceID,
                  binding.controllerGeneration == session.codexControllerGeneration
            else {
                return false
            }
            switch scope {
            case .initialDiscovery:
                return true
            case let .review(requestID, gateGeneration):
                return session.pendingCodexHookReview?.id == requestID
                    && session.codexHookGateGeneration == gateGeneration
                    && session.codexHookGateActiveBinding == binding
            }
        }
    }

    private func codexHookGateBinding(
        for session: AgentTabSession,
        controller: any CodexSessionControlling
    ) -> AgentTabSession.CodexHookGateBindingIdentity {
        .init(
            controllerInstanceID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration
        )
    }

    private func isCurrentCodexHookGateBinding(
        _ binding: AgentTabSession.CodexHookGateBindingIdentity,
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) -> Bool {
        guard let currentController = session.codexController else { return false }
        return Self.sameCodexControllerInstance(currentController, controller)
            && binding == codexHookGateBinding(for: session, controller: controller)
    }

    private func synchronizeCodexThreadReferenceAfterHookGate(
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) {
        guard let currentController = session.codexController,
              Self.sameCodexControllerInstance(currentController, controller),
              let reference = controller.currentSessionReference
        else {
            return
        }
        let conversationID = reference.conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !conversationID.isEmpty,
              conversationID != session.codexConversationID
              || reference.rolloutPath != session.codexRolloutPath
        else {
            return
        }
        session.codexConversationID = conversationID
        session.codexRolloutPath = reference.rolloutPath
        session.providerCleanupHandle = ProviderConversationCleanupHandle(
            provider: AgentProviderKind.codexExec.rawValue,
            conversationID: conversationID,
            rolloutPath: reference.rolloutPath
        )
        session.codexModel = reference.model
        session.codexReasoningEffort = reference.reasoningEffort
        session.isDirty = true
        viewModel?.scheduleSave(for: session.tabID)
    }

    private func publishCodexHookGateState(for session: AgentTabSession) {
        viewModel?.reconcileInteractiveRunState(session)
        updateCodexStallWatchdogState(for: session)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.publishMCPStateChange(for: session)
    }

    private func finishCodexHookReviewAttempt(
        session: AgentTabSession,
        request: AgentCodexHookReviewRequest,
        phase: AgentCodexHookReviewRequest.Phase,
        errorMessage: String?
    ) {
        session.codexHookGateAttemptToken = nil
        var transitionedRequest = request
        transitionedRequest.phase = phase
        transitionedRequest.errorMessage = errorMessage
        session.pendingCodexHookReview = transitionedRequest
        publishCodexHookGateState(for: session)
    }

    private func codexHookReviewRequest(
        session: AgentTabSession,
        executionCWD: String,
        hooks: [CodexHookMetadata],
        warnings: [String],
        phase: AgentCodexHookReviewRequest.Phase,
        errorMessage: String? = nil
    ) -> AgentCodexHookReviewRequest {
        AgentCodexHookReviewRequest(
            tabID: session.tabID,
            runAttemptID: session.activeRunAttemptID,
            runID: session.runID,
            executionCWD: executionCWD,
            hooks: hooks.map(AgentCodexHookReviewHook.init(metadata:)),
            warnings: warnings,
            phase: phase,
            errorMessage: errorMessage,
            gateGeneration: session.codexHookGateGeneration
        )
    }

    /// Codex diagnostics can be long and span several lines, so a transcript or review message
    /// shows only the first three, each flattened to one line of at most 300 characters.
    private static func codexHookDiagnosticSummary(_ diagnostics: [String]) -> String? {
        let details = diagnostics.prefix(3).map { raw in
            let normalized = raw
                .components(separatedBy: .newlines)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return String(normalized.prefix(300))
        }.filter { !$0.isEmpty }
        return details.isEmpty ? nil : details.joined(separator: "; ")
    }

    private func codexHookDiscoveryFailureMessage(_ error: Error) -> String {
        if let hookError = error as? CodexHookTrustError,
           case let .discoveryFailed(cwdErrors) = hookError,
           let summary = Self.codexHookDiagnosticSummary(cwdErrors)
        {
            return "Codex hook discovery failed: \(summary)"
        }
        return (error as? LocalizedError)?.errorDescription
            ?? "Codex hook discovery failed. Retry hook discovery."
    }

    /// Records hook-discovery warnings that arrived with nothing to review, which would otherwise
    /// pass unseen. A review already lists its warnings, so only the gate's no-review path calls
    /// this.
    private func appendCodexHookDiscoveryWarningNotice(
        _ warnings: [String],
        session: AgentTabSession
    ) {
        guard !warnings.isEmpty else { return }
        let detail = Self.codexHookDiagnosticSummary(warnings).map { ": \($0)" } ?? ""
        let notice = "Codex reported \(warnings.count) hook discovery warning(s), so some hooks may not be loaded\(detail). "
            + "Global hooks are copied from ~/.codex/hooks.json at launch and are edited there."
        session.appendItem(AgentChatItem.system(
            notice,
            sequenceIndex: session.nextSequenceIndex
        ))
        viewModel?.scheduleSave(for: session.tabID)
    }

    private func codexHookExecutionCWD(for session: AgentTabSession) -> String {
        if let path = session.codexControllerWorkspacePaths?.executionDirectory,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return path
        }
        if let paths = try? runtimeWorkspacePathsProvider(session),
           let path = paths.executionDirectory,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return path
        }
        return "<execution-cwd-unavailable>"
    }

    private func suspendForCodexHookReview(
        session: AgentTabSession,
        binding: AgentTabSession.CodexHookGateBindingIdentity
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled,
                      session.codexHookGateActiveBinding == binding,
                      session.hasPendingCodexHookReviewRequest,
                      session.codexHookReviewContinuation == nil
                else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                session.codexHookReviewContinuation = continuation
            }
        } onCancel: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session,
                      session.codexHookGateActiveBinding == binding
                else { return }
                session.resetCodexHookGateBinding()
                self.publishCodexHookGateState(for: session)
            }
        }
    }

    private func awaitActiveCodexHookGate(
        session: AgentTabSession,
        binding: AgentTabSession.CodexHookGateBindingIdentity
    ) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled,
                      session.codexHookGateActiveBinding == binding,
                      session.hasActiveCodexHookGateOperation
                else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                session.codexHookGateCoalescedContinuations[waiterID] = continuation
            }
        } onCancel: { [weak session] in
            Task { @MainActor in
                session?.cancelCodexHookGateCoalescedWaiter(waiterID)
            }
        }
    }

    private func gateFirstTurnForCodexHooks(
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async throws -> UUID? {
        let binding = codexHookGateBinding(for: session, controller: controller)
        if session.hasActiveCodexHookGateOperation {
            guard session.codexHookGateActiveBinding == binding else {
                throw AgentCodexHookReviewResolutionError.staleController
            }
            try await awaitActiveCodexHookGate(session: session, binding: binding)
            synchronizeCodexThreadReferenceAfterHookGate(
                session: session,
                controller: controller
            )
            return nil
        }
        if session.codexHookGateBindingMemo == binding {
            return nil
        }

        session.codexHookGateGeneration &+= 1
        session.codexHookGateActiveBinding = binding
        session.codexHookGateAudit = nil
        let dispatchOwnerToken = UUID()
        session.codexHookGateDispatchOwnerToken = dispatchOwnerToken
        let attemptToken = UUID()
        session.codexHookGateAttemptToken = attemptToken
        let authority = CodexHookGateOperationAuthority(
            attemptToken: attemptToken,
            scope: .initialDiscovery,
            binding: binding
        )

        do {
            let inventory = try await controller.listHooksForCurrentWorkspace()
            try Task.checkCancellation()
            guard authority.isCurrent(in: session) else {
                throw CancellationError()
            }
            let unresolved = inventory.unresolvedReviewableHooks
            if unresolved.isEmpty {
                session.codexHookGateAttemptToken = nil
                session.codexHookGateInventoryFingerprint = nil
                session.codexHookGateBindingMemo = binding
                appendCodexHookDiscoveryWarningNotice(inventory.warnings, session: session)
                synchronizeCodexThreadReferenceAfterHookGate(
                    session: session,
                    controller: controller
                )
                return dispatchOwnerToken
            }
            session.codexHookGateAttemptToken = nil
            session.codexHookGateInventoryFingerprint = inventory.fingerprint
            session.pendingCodexHookReview = codexHookReviewRequest(
                session: session,
                executionCWD: inventory.executionCWD,
                hooks: unresolved,
                warnings: inventory.warnings,
                phase: .reviewRequired
            )
        } catch is CancellationError {
            if session.codexHookGateAttemptToken == attemptToken {
                session.resetCodexHookGateBinding()
            }
            throw CancellationError()
        } catch {
            guard authority.isCurrent(in: session) else {
                throw CancellationError()
            }
            session.codexHookGateAttemptToken = nil
            session.codexHookGateInventoryFingerprint = nil
            session.pendingCodexHookReview = codexHookReviewRequest(
                session: session,
                executionCWD: codexHookExecutionCWD(for: session),
                hooks: [],
                warnings: [],
                phase: .discoveryFailed,
                errorMessage: codexHookDiscoveryFailureMessage(error)
            )
        }

        publishCodexHookGateState(for: session)
        try await suspendForCodexHookReview(session: session, binding: binding)
        synchronizeCodexThreadReferenceAfterHookGate(
            session: session,
            controller: controller
        )
        return dispatchOwnerToken
    }

    func resolveCodexHookReview(
        session: AgentTabSession,
        requestID: UUID,
        decision: AgentCodexHookReviewDecision
    ) async throws {
        guard var request = session.pendingCodexHookReview else {
            throw AgentCodexHookReviewResolutionError.noPendingReview
        }
        guard request.id == requestID else {
            throw AgentCodexHookReviewResolutionError.staleRequest(currentID: request.id)
        }
        guard request.phase != .submitting, request.phase != .discovering else {
            throw AgentCodexHookReviewResolutionError.busy
        }
        guard let controller = session.codexController,
              let binding = session.codexHookGateActiveBinding,
              request.gateGeneration == session.codexHookGateGeneration,
              isCurrentCodexHookGateBinding(binding, session: session, controller: controller)
        else {
            throw AgentCodexHookReviewResolutionError.staleController
        }

        switch decision {
        case .continueWithoutHooks:
            guard request.phase.allowsContinueWithoutHooks else {
                throw AgentCodexHookReviewResolutionError.invalidDecision
            }
            guard !isCodexHookApprovalStrictModeEnabled() else {
                throw AgentCodexHookReviewResolutionError.strictModeRequiresApproval
            }
            let skippedCount = request.phase == .discoveryFailed ? nil : request.hooks.count
            let skippedDescription = skippedCount.map { "\($0) Codex hook(s)" }
                ?? "an unknown number of Codex hooks"
            completeCodexHookReview(
                session: session,
                request: request,
                binding: binding,
                status: .continuedWithoutHooks,
                approvedCount: 0,
                skippedCount: skippedCount,
                notice: "Continued without trusting \(skippedDescription). Trusted and managed hooks can still run."
            )

        case .retryDiscovery:
            guard request.phase.allowsDiscoveryRetry else {
                throw AgentCodexHookReviewResolutionError.invalidDecision
            }
            request.phase = .discovering
            request.errorMessage = nil
            session.pendingCodexHookReview = request
            let token = UUID()
            session.codexHookGateAttemptToken = token
            let authority = CodexHookGateOperationAuthority(
                attemptToken: token,
                scope: .review(requestID: requestID, gateGeneration: request.gateGeneration),
                binding: binding
            )
            publishCodexHookGateState(for: session)
            do {
                let inventory = try await controller.listHooksForCurrentWorkspace()
                try Task.checkCancellation()
                guard authority.isCurrent(in: session) else { return }
                applyCodexHookInventoryRefresh(
                    inventory,
                    session: session,
                    priorRequest: request,
                    binding: binding
                )
            } catch is CancellationError {
                guard session.codexHookGateAttemptToken == token else { return }
                session.resetCodexHookGateBinding()
                publishCodexHookGateState(for: session)
            } catch {
                guard authority.isCurrent(in: session) else { return }
                finishCodexHookReviewAttempt(
                    session: session,
                    request: request,
                    phase: .discoveryFailed,
                    errorMessage: codexHookDiscoveryFailureMessage(error)
                )
            }

        case let .approveSelected(hookKeys):
            guard !hookKeys.isEmpty,
                  Set(hookKeys.map(CodexHookUTF8Identity.init)).count == hookKeys.count
            else {
                throw AgentCodexHookReviewResolutionError.invalidSelection
            }
            let requestedKeys = Set(hookKeys.map(CodexHookUTF8Identity.init))
            let selected = request.hooks.filter { requestedKeys.contains(CodexHookUTF8Identity($0.key)) }
            guard selected.count == hookKeys.count else {
                throw AgentCodexHookReviewResolutionError.invalidSelection
            }
            let allUnresolvedKeys = Set(request.hooks.map { CodexHookUTF8Identity($0.key) })
            guard !isCodexHookApprovalStrictModeEnabled() || requestedKeys == allUnresolvedKeys else {
                throw AgentCodexHookReviewResolutionError.strictModeRequiresApproval
            }
            try await submitCodexHookApproval(
                session: session,
                request: request,
                candidates: selected.map(\.trustCandidate),
                status: .approvedSelected,
                controller: controller,
                binding: binding
            )

        case .approveAll:
            guard !request.hooks.isEmpty else {
                throw AgentCodexHookReviewResolutionError.invalidSelection
            }
            try await submitCodexHookApproval(
                session: session,
                request: request,
                candidates: request.trustCandidates,
                status: .approvedAll,
                controller: controller,
                binding: binding
            )
        }
    }

    private func submitCodexHookApproval(
        session: AgentTabSession,
        request: AgentCodexHookReviewRequest,
        candidates: [CodexHookTrustCandidate],
        status: AgentCodexHookGateAudit.Status,
        controller: any CodexSessionControlling,
        binding: AgentTabSession.CodexHookGateBindingIdentity
    ) async throws {
        guard request.phase.allowsTrustDecision, let fingerprint = session.codexHookGateInventoryFingerprint else {
            throw AgentCodexHookReviewResolutionError.invalidDecision
        }
        var submittingRequest = request
        submittingRequest.phase = .submitting
        submittingRequest.errorMessage = nil
        session.pendingCodexHookReview = submittingRequest
        let token = UUID()
        session.codexHookGateAttemptToken = token
        let authority = CodexHookGateOperationAuthority(
            attemptToken: token,
            scope: .review(requestID: request.id, gateGeneration: request.gateGeneration),
            binding: binding
        )
        publishCodexHookGateState(for: session)

        do {
            let verified = try await controller.trustHooksForCurrentWorkspace(
                expectedCandidates: candidates,
                expectedInventoryFingerprint: fingerprint
            )
            try Task.checkCancellation()
            guard authority.isCurrent(in: session) else { return }
            guard verified.verifies(candidates) else {
                finishCodexHookReviewAttempt(
                    session: session,
                    request: request,
                    phase: .verificationFailed,
                    errorMessage: CodexHookTrustError.postWriteVerificationFailed(latest: verified).localizedDescription
                )
                return
            }
            let approvedIdentities = Set(candidates.map(\.selectionIdentity))
            let expectedSkippedIdentities = Set(request.trustCandidates.map(\.selectionIdentity))
                .subtracting(approvedIdentities)
            let verifiedUnresolvedIdentities = Set(verified.unresolvedReviewableHooks.map(\.selectionIdentity))
            let strictModeRequiresRefresh = isCodexHookApprovalStrictModeEnabled()
                && !verifiedUnresolvedIdentities.isEmpty
            guard !strictModeRequiresRefresh,
                  verifiedUnresolvedIdentities.isSubset(of: expectedSkippedIdentities)
            else {
                applyCodexHookInventoryRefresh(
                    verified,
                    session: session,
                    priorRequest: request,
                    binding: binding
                )
                return
            }
            let selectionSkippedCount = max(0, request.hooks.count - candidates.count)
            completeCodexHookReview(
                session: session,
                request: request,
                binding: binding,
                status: status,
                approvedCount: candidates.count,
                skippedCount: selectionSkippedCount,
                notice: "Trusted \(candidates.count) Codex hook(s) and left \(verifiedUnresolvedIdentities.count) untrusted."
            )
        } catch is CancellationError {
            guard session.codexHookGateAttemptToken == token else { return }
            session.resetCodexHookGateBinding()
            publishCodexHookGateState(for: session)
        } catch let error as CodexHookTrustError {
            guard authority.isCurrent(in: session) else { return }
            switch error {
            case let .inventoryChanged(replacement):
                session.codexHookGateAttemptToken = nil
                applyCodexHookInventoryRefresh(
                    replacement,
                    session: session,
                    priorRequest: request,
                    binding: binding
                )
            case .postWriteVerificationFailed:
                finishCodexHookReviewAttempt(
                    session: session,
                    request: request,
                    phase: .verificationFailed,
                    errorMessage: error.localizedDescription
                )
            default:
                finishCodexHookReviewAttempt(
                    session: session,
                    request: request,
                    phase: .writeFailed,
                    errorMessage: error.localizedDescription
                )
            }
        } catch {
            guard authority.isCurrent(in: session) else { return }
            finishCodexHookReviewAttempt(
                session: session,
                request: request,
                phase: .writeFailed,
                errorMessage: error.localizedDescription
            )
        }
    }

    private func applyCodexHookInventoryRefresh(
        _ inventory: CodexHookInventory,
        session: AgentTabSession,
        priorRequest: AgentCodexHookReviewRequest,
        binding: AgentTabSession.CodexHookGateBindingIdentity
    ) {
        let unresolved = inventory.unresolvedReviewableHooks
        if unresolved.isEmpty {
            completeCodexHookReview(
                session: session,
                request: priorRequest,
                binding: binding,
                status: .resolvedExternally,
                approvedCount: 0,
                skippedCount: 0,
                notice: "Codex hooks were resolved externally after the review was shown."
            )
            return
        }
        session.codexHookGateAttemptToken = nil
        session.codexHookGateInventoryFingerprint = inventory.fingerprint
        session.pendingCodexHookReview = codexHookReviewRequest(
            session: session,
            executionCWD: inventory.executionCWD,
            hooks: unresolved,
            warnings: inventory.warnings,
            phase: .reviewRequired
        )
        publishCodexHookGateState(for: session)
    }

    private func completeCodexHookReview(
        session: AgentTabSession,
        request: AgentCodexHookReviewRequest,
        binding: AgentTabSession.CodexHookGateBindingIdentity,
        status: AgentCodexHookGateAudit.Status,
        approvedCount: Int,
        skippedCount: Int?,
        notice: String
    ) {
        guard session.pendingCodexHookReview?.id == request.id,
              session.codexHookGateActiveBinding == binding
        else { return }
        let continuation = session.codexHookReviewContinuation
        session.codexHookReviewContinuation = nil
        session.pendingCodexHookReview = nil
        session.codexHookGateAttemptToken = nil
        session.codexHookGateInventoryFingerprint = nil
        session.codexHookGateBindingMemo = binding
        session.codexHookGateAudit = AgentCodexHookGateAudit(
            status: status,
            approvedCount: approvedCount,
            skippedCount: skippedCount,
            resolvedAt: Date(),
            interactionID: request.id
        )
        session.appendItem(AgentChatItem.system(
            notice,
            sequenceIndex: session.nextSequenceIndex
        ))
        viewModel?.scheduleSave(for: session.tabID)
        publishCodexHookGateState(for: session)
        continuation?.resume()
    }

    private static func isCodexWaitingOnUserInputFlag(_ flag: String) -> Bool {
        let normalized = normalizedCodexActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("user")
            && normalized.contains("input")
    }

    private static func isCodexWaitingOnApprovalFlag(_ flag: String) -> Bool {
        let normalized = normalizedCodexActiveFlag(flag)
        return normalized.contains("waiting")
            && normalized.contains("approval")
    }

    private static func normalizedCodexActiveFlag(_ flag: String) -> String {
        flag
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .lowercased()
    }

    private func reconcileCodexReportedWaitingFlags(
        _ activeFlags: [String],
        session: AgentTabSession
    ) {
        guard session.runState.isActive else { return }
        if activeFlags.contains(where: Self.isCodexWaitingOnUserInputFlag),
           session.pendingUserInputRequest == nil,
           session.queuedUserInputRequests.isEmpty
        {
            setRunningStatus("Codex reports it is waiting for user input…", source: .transport, session: session, urgent: true)
            return
        }
        if activeFlags.contains(where: Self.isCodexWaitingOnApprovalFlag),
           session.pendingApproval == nil,
           session.queuedApprovalRequests.isEmpty,
           !session.hasPendingCodexHookReviewWait,
           session.pendingPermissionsRequest == nil,
           session.pendingMCPElicitationRequest == nil,
           session.queuedMCPElicitationRequests.isEmpty,
           session.runState != .waitingForApproval
        {
            setRunningStatus("Codex reports it is waiting for approval…", source: .transport, session: session, urgent: true)
        }
    }

    private func isRepoPromptTrackerToolName(_ toolName: String) -> Bool {
        guard let toolName = AgentToolNamePolicy.accepted(toolName) else { return false }
        if AgentToolTrackingSupport.isRepoPromptTool(toolName) {
            return true
        }
        let normalized = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let server = MCPIntegrationHelper.repoPromptMCPServerName.lowercased()
        return normalized.hasPrefix("mcp__\(server)__")
            || normalized.hasPrefix("mcp_\(server)__")
            || normalized.hasPrefix("\(server)__")
            || normalized.hasPrefix("\(server)_")
    }

    private static func canonicalNativeToolFallbackSignature(
        toolName: String,
        argsJSON: String?
    ) -> String {
        let normalizedToolName = normalizedExternalToolName(toolName) ?? toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let canonicalArgs: String = {
            guard let trimmedArgs = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedArgs.isEmpty
            else {
                return ""
            }
            guard let data = trimmedArgs.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = JSONDictionaryHelpers.prettyJSONString(from: object, sortedKeys: true)
            else {
                return trimmedArgs
            }
            return pretty.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        return normalizedToolName + "\n" + canonicalArgs
    }

    private static func matchingNativeToolLivenessKey(
        in state: NativeToolLivenessState,
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?
    ) -> NativeToolLivenessState.Key? {
        if let invocationID,
           let exact = state.inFlight.first(where: { $0.key.invocationID == invocationID })?.key
        {
            return exact
        }
        let fallbackSignature = canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        let candidate = state.inFlight
            .filter { $0.key.fallbackSignature == fallbackSignature }
            .max { lhs, rhs in lhs.value.lastSignalAt < rhs.value.lastSignalAt }
        return candidate?.key
    }

    private static func matchingNativeToolLivenessKeyForRunningSignal(
        in state: NativeToolLivenessState,
        invocationID: UUID?,
        processID: String?
    ) -> NativeToolLivenessState.Key? {
        if let invocationID,
           let exact = state.inFlight.first(where: { $0.key.invocationID == invocationID })?.key
        {
            return exact
        }
        if let processID,
           let exact = state.inFlight.first(where: { $0.value.processID == processID })?.key
        {
            return exact
        }
        let bashCandidates = state.inFlight.filter {
            normalizedExternalToolName($0.value.toolName) == "bash"
        }
        guard !bashCandidates.isEmpty else {
            return nil
        }
        if bashCandidates.count == 1 {
            return bashCandidates.first?.key
        }
        let candidate = bashCandidates.max { lhs, rhs in
            lhs.value.lastSignalAt < rhs.value.lastSignalAt
        }
        return candidate?.key
    }

    private func clearCodexNativeToolLiveness(_ session: AgentTabSession) {
        session.codexNativeToolLiveness = .init()
    }

    private func currentAuthoritativeNativeToolTurnID(
        for session: AgentTabSession
    ) -> String? {
        guard let identity = session.codexAuthoritativeActiveTurn,
              authoritativeCodexTurnIsCurrent(identity, session: session)
        else {
            return nil
        }
        return identity.turnID
    }

    private func noteCodexNativeToolCall(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        session: AgentTabSession,
        at timestamp: Date
    ) {
        guard !AgentToolTrackingSupport.isRepoPromptTool(toolName) else { return }
        let key = Self.matchingNativeToolLivenessKey(
            in: session.codexNativeToolLiveness,
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON
        ) ?? NativeToolLivenessState.Key(
            invocationID: invocationID,
            fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        )
        let existing = session.codexNativeToolLiveness.inFlight[key]
        session.codexNativeToolLiveness.inFlight[key] = .init(
            toolName: toolName,
            turnID: existing?.turnID ?? currentAuthoritativeNativeToolTurnID(for: session),
            startedAt: existing?.startedAt ?? timestamp,
            lastSignalAt: timestamp,
            processID: existing?.processID,
            sawRunningUpdate: existing?.sawRunningUpdate ?? false
        )
    }

    private func noteCodexNativeToolRunningSignal(
        invocationID: UUID?,
        processID: String?,
        session: AgentTabSession,
        at timestamp: Date
    ) {
        let key = Self.matchingNativeToolLivenessKeyForRunningSignal(
            in: session.codexNativeToolLiveness,
            invocationID: invocationID,
            processID: processID
        ) ?? {
            guard invocationID != nil else { return nil }
            return NativeToolLivenessState.Key(
                invocationID: invocationID,
                fallbackSignature: "bash\ninvocation:\(invocationID?.uuidString ?? "nil")"
            )
        }()
        guard let key else { return }
        let existing = session.codexNativeToolLiveness.inFlight[key]
        let normalizedProcessID = processID?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.codexNativeToolLiveness.inFlight[key] = .init(
            toolName: existing?.toolName ?? "bash",
            turnID: existing?.turnID ?? currentAuthoritativeNativeToolTurnID(for: session),
            startedAt: existing?.startedAt ?? timestamp,
            lastSignalAt: timestamp,
            processID: (normalizedProcessID?.isEmpty == false ? normalizedProcessID : nil) ?? existing?.processID,
            sawRunningUpdate: true
        )
    }

    private func completeCodexNativeTool(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        session: AgentTabSession
    ) {
        guard !AgentToolTrackingSupport.isRepoPromptTool(toolName), let key = Self.matchingNativeToolLivenessKey(
            in: session.codexNativeToolLiveness,
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON
        ) else {
            return
        }
        session.codexNativeToolLiveness.inFlight.removeValue(forKey: key)
    }

    private func hardLocalToolLivenessReasons(for session: AgentTabSession) -> [String] {
        var reasons: [String] = []
        if hasActiveRepoPromptTools(for: session) {
            reasons.append("repoprompt-mcp")
        }
        if hasActiveAgentRunWaits(for: session) {
            reasons.append("agent-run-wait")
        }
        return reasons
    }

    private func hasSoftLocalToolLiveness(for session: AgentTabSession) -> Bool {
        !session.codexNativeToolLiveness.inFlight.isEmpty
    }

    private enum SnapshotNativeToolIdentityMatch {
        case invocationID
        case processID
    }

    private static func isSnapshotCommandExecutionToolName(_ normalizedToolName: String?) -> Bool {
        switch normalizedToolName {
        case "bash", "exec", "wait", "write_stdin":
            true
        default:
            false
        }
    }

    private func snapshotToolKindIsCompatible(
        _ item: CodexNativeSessionController.ThreadSnapshot.ToolItemObservation,
        execution: AgentModeViewModel.CodexNativeToolLivenessState.Execution
    ) -> Bool {
        let normalizedToolName = Self.normalizedExternalToolName(execution.toolName)
        return switch item.kind {
        case .commandExecution:
            Self.isSnapshotCommandExecutionToolName(normalizedToolName)
        case .mcpToolCall, .dynamicToolCall:
            normalizedToolName != "bash"
                && Self.normalizedExternalToolName(item.toolName).map { $0 == normalizedToolName } == true
        case .fileChange:
            normalizedToolName == "apply_patch"
        }
    }

    private func correlatedNativeToolSpan(
        for item: CodexNativeSessionController.ThreadSnapshot.ToolItemObservation,
        among snapshotItems: [CodexNativeSessionController.ThreadSnapshot.ToolItemObservation],
        authoritativeTurnID: String,
        session: AgentTabSession
    ) -> (
        key: NativeToolLivenessState.Key,
        execution: NativeToolLivenessState.Execution,
        identity: SnapshotNativeToolIdentityMatch
    )? {
        guard item.turnID == authoritativeTurnID else { return nil }
        let eligibleSpans = session.codexNativeToolLiveness.inFlight.filter {
            $0.value.turnID == authoritativeTurnID
                && snapshotToolKindIsCompatible(item, execution: $0.value)
        }

        if let invocationID = item.invocationID {
            let invocationMatches = eligibleSpans.filter { $0.key.invocationID == invocationID }
            if invocationMatches.count == 1 {
                let snapshotIdentityMatches = snapshotItems.filter {
                    $0.turnID == authoritativeTurnID && $0.invocationID == invocationID
                }
                guard snapshotIdentityMatches.count == 1, let match = invocationMatches.first else {
                    return nil
                }
                return (match.key, match.value, .invocationID)
            }
            guard invocationMatches.isEmpty else { return nil }
        }

        guard item.kind == .commandExecution,
              let processID = item.processID,
              !Self.canonicalProcessIDSet(processID).isEmpty
        else {
            return nil
        }
        let processMatches = eligibleSpans.filter {
            Self.processIDsMatch($0.value.processID, processID)
        }
        // `itemsView: full` is the authority that makes handle uniqueness meaningful:
        // every command item in the active turn must participate in this ambiguity check.
        let snapshotProcessMatches = snapshotItems.filter {
            $0.turnID == authoritativeTurnID
                && $0.kind == .commandExecution
                && Self.processIDsMatch($0.processID, processID)
        }
        guard processMatches.count == 1,
              snapshotProcessMatches.count == 1,
              let match = processMatches.first
        else {
            return nil
        }
        return (match.key, match.value, .processID)
    }

    private func probeCorroboratesOpenNativeTool(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot,
        session: AgentTabSession
    ) -> Bool {
        guard hasSoftLocalToolLiveness(for: session),
              snapshot.hasActiveTurn,
              snapshot.hasAuthoritativeActiveTurnItems,
              let authoritativeTurnID = currentAuthoritativeNativeToolTurnID(for: session),
              snapshot.activeTurnIDs.contains(authoritativeTurnID)
        else {
            return false
        }
        let runningItems = snapshot.activeToolItems.filter {
            $0.turnID == authoritativeTurnID && $0.status == .inProgress
        }
        return runningItems.contains { item in
            correlatedNativeToolSpan(
                for: item,
                among: snapshot.activeToolItems,
                authoritativeTurnID: authoritativeTurnID,
                session: session
            ) != nil
        }
    }

    private func reconcileTerminalNativeToolItems(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot,
        session: AgentTabSession
    ) {
        guard snapshot.hasAuthoritativeActiveTurnItems,
              let authoritativeTurnID = currentAuthoritativeNativeToolTurnID(for: session),
              snapshot.activeTurnIDs.contains(authoritativeTurnID)
        else {
            return
        }
        let terminalItems = snapshot.activeToolItems.filter {
            $0.turnID == authoritativeTurnID && $0.status == .terminal
        }
        guard !terminalItems.isEmpty else { return }

        var reconciledKeys: Set<NativeToolLivenessState.Key> = []
        for item in terminalItems {
            guard let match = correlatedNativeToolSpan(
                for: item,
                among: snapshot.activeToolItems,
                authoritativeTurnID: authoritativeTurnID,
                session: session
            ), reconciledKeys.insert(match.key).inserted else {
                continue
            }

            if item.kind == .commandExecution {
                let liveState: AgentModeViewModel.BashLiveExecutionState?
                switch match.identity {
                case .invocationID:
                    liveState = existingBashExecutionLookup(
                        invocationID: match.key.invocationID,
                        processID: nil,
                        fallbackSignature: nil,
                        session: session
                    )?.state
                case .processID:
                    if let processID = item.processID,
                       let spanInvocationID = match.key.invocationID
                    {
                        let matches = session.bashLiveExecutionByKey.values.filter {
                            $0.invocationID == spanInvocationID
                                && Self.processIDsMatch($0.processID, processID)
                        }
                        liveState = matches.count == 1 ? matches[0] : nil
                    } else {
                        liveState = nil
                    }
                }
                if let liveState {
                    _ = finalizeLiveBashExecution(
                        toolName: liveState.toolName,
                        invocationID: liveState.invocationID,
                        argsJSON: session.items.first(where: { $0.id == liveState.transcriptItemID })?.toolArgsJSON,
                        resultJSON: nil,
                        statusWord: "finished",
                        isError: nil,
                        session: session,
                        observedAt: Date()
                    )
                }
            }
            session.codexNativeToolLiveness.inFlight.removeValue(forKey: match.key)
        }
    }

    private func deferCodexWatchdogUntilNextProbeWindow(
        for session: AgentTabSession,
        reason: String,
        now: Date = Date()
    ) -> Bool {
        guard codexStallWatchdogProbeThreshold > 0 else {
            return false
        }
        let nextProbeDate = now.addingTimeInterval(codexStallWatchdogProbeThreshold)
        if let existingSuppressUntil = session.codexWatchdogState.suppressUntil,
           existingSuppressUntil > nextProbeDate
        {
            logCodex(
                "[AgentModeVM][CodexWatchdog] preserving watchdog suppression for tab \(session.tabID) reason=\(reason) until=\(existingSuppressUntil.timeIntervalSince1970)"
            )
            return true
        }
        session.codexWatchdogState.suppressUntil = nextProbeDate
        logCodex(
            "[AgentModeVM][CodexWatchdog] deferring watchdog until next probe window for tab \(session.tabID) reason=\(reason) until=\(nextProbeDate.timeIntervalSince1970)"
        )
        return true
    }

    private static func codexWatchdogProbeFingerprint(
        _ snapshot: CodexNativeSessionController.ThreadSnapshot
    ) -> String {
        let runtimeKind = switch snapshot.runtimeStatus {
        case .notLoaded:
            "not-loaded"
        case .idle:
            "idle"
        case .systemError:
            "system-error"
        case .active:
            "active"
        }
        return [
            runtimeKind,
            snapshot.conversationID,
            snapshot.currentTurnID ?? "",
            snapshot.activeTurnIDs.sorted().joined(separator: "\u{1E}"),
            snapshot.activeFlags.sorted().joined(separator: "\u{1E}"),
            snapshot.activeToolItems.map {
                "\(String(describing: $0.kind)):\(String(describing: $0.status))"
            }.sorted().joined(separator: "\u{1E}"),
            snapshot.latestTurnStatus.map { String(describing: $0) } ?? ""
        ].joined(separator: "\u{1F}")
    }

    private func activeCodexProbeShouldReattach(
        fingerprint: String,
        session: AgentTabSession,
        referenceDate: Date,
        now: Date = Date()
    ) -> Bool {
        let probeKind = "active"
        let previousFingerprint = session.codexWatchdogState.lastAmbiguousProbeKind == probeKind
            ? session.codexWatchdogState.lastAmbiguousProbeFingerprint
            : nil
        if let previousFingerprint, previousFingerprint != fingerprint {
            recordCodexWatchdogProgress(for: session, at: now)
            session.codexWatchdogState.lastAmbiguousProbeKind = probeKind
            session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
            recordCodexWatchdogTransition(
                "snapshotDelta",
                session: session,
                fields: ["kind": probeKind]
            )
            logCodex(
                "[AgentModeVM][CodexWatchdog] active probe changed for tab \(session.tabID); treating the delta as progress"
            )
            return false
        }

        session.codexWatchdogState.lastAmbiguousProbeKind = probeKind
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
        session.codexWatchdogState.ambiguousActiveProbeCount += 1
        let recoveryDeadline = referenceDate.addingTimeInterval(codexStallWatchdogRecoveryThreshold)
        if recoveryDeadline > now {
            session.codexWatchdogState.suppressUntil = recoveryDeadline
            recordCodexWatchdogTransition(
                "probeDeferred",
                session: session,
                fields: [
                    "kind": probeKind,
                    "probeCount": String(session.codexWatchdogState.ambiguousActiveProbeCount)
                ]
            )
            return false
        }

        if previousFingerprint == nil {
            _ = deferCodexWatchdogUntilNextProbeWindow(
                for: session,
                reason: "late-first-active-probe",
                now: now
            )
            return false
        }
        _ = deferCodexWatchdogUntilNextProbeWindow(
            for: session,
            reason: "active-reattach",
            now: now
        )
        return true
    }

    private func ambiguousCodexProbeShouldDefer(
        fingerprint: String,
        kind: String,
        session: AgentTabSession,
        referenceDate: Date,
        now: Date = Date()
    ) -> Bool {
        let previousFingerprint = session.codexWatchdogState.lastAmbiguousProbeKind == kind
            ? session.codexWatchdogState.lastAmbiguousProbeFingerprint
            : nil
        if let previousFingerprint, previousFingerprint != fingerprint {
            recordCodexWatchdogProgress(for: session, at: now)
            session.codexWatchdogState.lastAmbiguousProbeKind = kind
            session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
            recordCodexWatchdogTransition(
                "snapshotDelta",
                session: session,
                fields: ["kind": kind]
            )
            return true
        }

        session.codexWatchdogState.lastAmbiguousProbeKind = kind
        session.codexWatchdogState.lastAmbiguousProbeFingerprint = fingerprint
        session.codexWatchdogState.ambiguousActiveProbeCount += 1
        let recoveryDeadline = referenceDate.addingTimeInterval(codexStallWatchdogRecoveryThreshold)
        if recoveryDeadline > now {
            session.codexWatchdogState.suppressUntil = recoveryDeadline
            recordCodexWatchdogTransition(
                "probeDeferred",
                session: session,
                fields: [
                    "kind": kind,
                    "probeCount": String(session.codexWatchdogState.ambiguousActiveProbeCount)
                ]
            )
            return true
        }

        guard previousFingerprint == nil else {
            return false
        }
        // A late first probe has no comparison sample. Confirm the idle thread once
        // more before automatic recovery so a delayed lifecycle event can win.
        return deferCodexWatchdogUntilNextProbeWindow(
            for: session,
            reason: "late-first-\(kind)-probe",
            now: now
        )
    }

    private func recordCodexWatchdogTransition(
        _ transition: String,
        session: AgentTabSession,
        fields: [String: String] = [:]
    ) {
        #if DEBUG
            guard AgentModePerfDiagnostics.isEnabled else { return }
            AgentModePerfDiagnostics.increment(
                "provider.codex.watchdog.\(transition)",
                tabID: session.tabID
            )
            var redactedFields = fields
            redactedFields["transition"] = transition
            AgentModePerfDiagnostics.event(
                "provider.codex.watchdog.transition",
                tabID: session.tabID,
                fields: redactedFields
            )
        #endif
    }

    /// Also runs when the Agent Mode view disappears. The runs go on then, so their watchdogs and
    /// sign-in recoveries stay. Whatever ends a run or takes its chat away cancels them.
    func stop() {
        stopCodexModelsSubscription()
        stopAllCodexIdleShutdownTasks()
        stopAllCodexThreadNameSyncTasks()
    }

    func stopRuntimeTasksForManagedLogout() {
        stopAllCodexIdleShutdownTasks()
        stopAllCodexStallWatchdogTasks()
        stopAllCodexThreadNameSyncTasks()
        codexRecoveryAttemptKeys.removeAll()
        codexActiveReattachAttemptKeys.removeAll()
        codexReattachReconciliationsByTabID.removeAll()
    }

    func updateCodexModelPolling() {
        guard let viewModel else { return }
        if viewModel.selectedAgent == .codexExec {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
        }
    }

    private func startCodexModelsSubscriptionIfNeeded() {
        guard codexModelsSubscriptionTask == nil else { return }
        codexModelsSubscriptionTask = Task { [weak self] in
            guard let self else { return }
            let stream = await CodexModelPollingService.shared.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard snapshot.isAuthorizedForPublication,
                          let self,
                          let viewModel
                    else { return }
                    // Update UI state — registry updates are owned by the polling service
                    viewModel.updateCodexDynamicModels(snapshot.models)
                    // Preserve existing "normalize selection after refresh" behavior
                    if let session = viewModel.activeSession, session.selectedAgent == .codexExec {
                        normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
                    }
                }
            }
        }
    }

    private func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    func modelOptions(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        let options = AgentModelCatalog.options(
            for: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
        guard agentKind == .codexExec else { return options }
        return Self.collapseCodexModelOptions(options)
    }

    func selectedModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> String {
        if agentKind == .codexExec,
           let option = modelOptions(
               for: .codexExec,
               availability: availability,
               codexDynamicModels: codexDynamicModels
           ).first(where: {
               $0.rawValue.caseInsensitiveCompare(rawModel) == .orderedSame
           })
        {
            return option.displayName
        }
        return AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels
        )
    }

    /// Tracks the last reasoning effort the user explicitly selected, so older
    /// persisted/global fallback paths still behave sensibly.
    private(set) var lastUsedReasoningEffort: CodexReasoningEffort?
    private(set) var lastUsedReasoningEffortByModelSlug: [String: CodexReasoningEffort] = [:]

    func recordLastUsedReasoningEffort(_ effort: CodexReasoningEffort?) {
        guard let effort else { return }
        lastUsedReasoningEffort = effort
    }

    func recordLastUsedReasoningEffort(
        _ effort: CodexReasoningEffort?,
        forModelRaw modelRaw: String?
    ) {
        guard effort?.isScopedToOneChat != true else { return }
        let slug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: modelRaw)
        guard let effort else {
            lastUsedReasoningEffortByModelSlug.removeValue(forKey: slug)
            return
        }
        lastUsedReasoningEffort = effort
        lastUsedReasoningEffortByModelSlug[slug] = effort
    }

    func selectedReasoningEffortDisplayName(raw: String?) -> String {
        guard let effort = CodexReasoningEffort.parse(raw) else {
            return CodexReasoningEffort.medium.displayName
        }
        return effort.displayName
    }

    func reasoningEffortOptions(
        forModelRaw rawModel: String,
        agentKind: AgentProviderKind,
        precomputedOptions: [AgentModelOption]? = nil
    ) -> [CodexReasoningEffort] {
        guard agentKind == .codexExec else { return [] }
        return codexEffortSupport(forModelRaw: rawModel, options: precomputedOptions ?? modelOptions(for: .codexExec))?
            .efforts ?? []
    }

    func defaultReasoningEffort(forModelRaw rawModel: String, agentKind: AgentProviderKind) -> CodexReasoningEffort? {
        guard agentKind == .codexExec else { return nil }
        return codexEffortSupport(forModelRaw: rawModel, options: modelOptions(for: .codexExec))?.defaultEffort
    }

    /// A model missing from `options` borrows the default model's efforts, except one scoped to one
    /// chat, which only a model that advertises it offers.
    private func codexEffortSupport(
        forModelRaw rawModel: String,
        options: [AgentModelOption]
    ) -> (efforts: [CodexReasoningEffort], defaultEffort: CodexReasoningEffort?)? {
        let normalizedRaw = Self.normalizedCodexSelectionModelRaw(from: rawModel)
        if let option = options.first(where: { $0.rawValue.caseInsensitiveCompare(normalizedRaw) == .orderedSame }) {
            return (option.supportedReasoningEfforts, option.defaultReasoningEffort ?? option.supportedReasoningEfforts.first)
        }
        guard let borrowed = defaultCodexModelOption(from: options) else { return nil }
        let efforts = borrowed.supportedReasoningEfforts.filter { !$0.isScopedToOneChat }
        return (efforts, borrowed.defaultReasoningEffort ?? efforts.first)
    }

    private func defaultCodexModelOption(
        from options: [AgentModelOption]
    ) -> AgentModelOption? {
        options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame &&
                $0.isProviderDefault
        }) ?? options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
        })
    }

    private func lastUsedReasoningEffort(
        forModelRaw modelRaw: String?,
        validOptions: [CodexReasoningEffort],
        includeGlobalFallback: Bool
    ) -> CodexReasoningEffort? {
        let slug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: modelRaw)
        var candidates: [CodexReasoningEffort?] = [
            lastUsedReasoningEffortByModelSlug[slug],
            CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug(defaults: preferenceDefaults)[slug]
        ]
        if includeGlobalFallback {
            candidates.append(lastUsedReasoningEffort)
            candidates.append(CodexAgentToolPreferences.lastUsedReasoningEffort(defaults: preferenceDefaults))
        }
        return candidates.lazy.compactMap(\.self).first { validOptions.contains($0) }
    }

    private static func collapseCodexModelOptions(_ options: [AgentModelOption]) -> [AgentModelOption] {
        struct Collapsed {
            var rawValue: String
            var displayName: String
            var description: String?
            var isPlaceholderDefault: Bool
            var isProviderDefault: Bool
            var supported: Set<CodexReasoningEffort>
            var defaultEffort: CodexReasoningEffort?
        }

        var byRaw: [String: Collapsed] = [:]
        var order: [String] = []

        for option in options {
            let specifier = CodexModelSpecifier(raw: option.rawValue)
            let normalizedRaw = option.isPlaceholderDefault
                ? AgentModel.defaultModel.rawValue
                : CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: option.rawValue)
            let key = normalizedRaw.lowercased()
            if byRaw[key] == nil {
                let isDefaultPlaceholder =
                    normalizedRaw.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
                order.append(key)
                byRaw[key] = Collapsed(
                    rawValue: normalizedRaw,
                    displayName: isDefaultPlaceholder
                        ? AgentModel.defaultModel.displayName
                        : Self.codexDisplayName(forBaseModel: normalizedRaw),
                    description: option.description,
                    isPlaceholderDefault: option.isPlaceholderDefault,
                    isProviderDefault: option.isProviderDefault,
                    supported: [],
                    defaultEffort: option.defaultReasoningEffort
                )
            }
            if option.isPlaceholderDefault {
                byRaw[key]?.isPlaceholderDefault = true
            }
            if option.isProviderDefault {
                byRaw[key]?.isProviderDefault = true
            }
            if byRaw[key]?.description?.isEmpty ?? true {
                byRaw[key]?.description = option.description
            }
            if let explicitDefault = option.defaultReasoningEffort {
                byRaw[key]?.defaultEffort = explicitDefault
            }
            if let parsedEffort = specifier.reasoningEffort {
                byRaw[key]?.supported.insert(parsedEffort)
                if option.isProviderDefault {
                    byRaw[key]?.defaultEffort = parsedEffort
                }
            }
            for supported in option.supportedReasoningEfforts {
                byRaw[key]?.supported.insert(supported)
            }
        }

        var collapsed: [AgentModelOption] = []
        for key in order {
            guard let record = byRaw[key] else { continue }
            let orderedEfforts = CodexReasoningEffort.displayOrder.filter { record.supported.contains($0) }
            collapsed.append(
                AgentModelOption(
                    rawValue: record.rawValue,
                    displayName: record.displayName,
                    description: record.description,
                    isPlaceholderDefault: record.isPlaceholderDefault,
                    isProviderDefault: record.isProviderDefault,
                    supportedReasoningEfforts: orderedEfforts,
                    // A chat takes an effort scoped to one chat only by choice, even when the model
                    // advertises it as the default.
                    defaultReasoningEffort: record.defaultEffort.flatMap { $0.isScopedToOneChat ? nil : $0 }
                )
            )
        }
        // `collapsed` should already be deduplicated by raw value, but use a
        // duplicate-tolerant init (keep-first) so we never trap on a stray
        // collision — insertion order is the meaningful signal here.
        let insertionOrderByRaw = Dictionary(
            collapsed.enumerated().map { index, option in
                (option.rawValue.lowercased(), index)
            },
            uniquingKeysWith: { existing, _ in existing }
        )
        return collapsed.sorted { lhs, rhs in
            if lhs.isPlaceholderDefault != rhs.isPlaceholderDefault {
                return lhs.isPlaceholderDefault && !rhs.isPlaceholderDefault
            }

            if AIModel.codexBaseModelPrecedes(lhs.rawValue, rhs.rawValue) {
                return true
            }
            if AIModel.codexBaseModelPrecedes(rhs.rawValue, lhs.rawValue) {
                return false
            }

            let leftInsertionOrder = insertionOrderByRaw[lhs.rawValue.lowercased()] ?? Int.max
            let rightInsertionOrder = insertionOrderByRaw[rhs.rawValue.lowercased()] ?? Int.max
            if leftInsertionOrder != rightInsertionOrder {
                return leftInsertionOrder < rightInsertionOrder
            }

            return ModelPickerStringOrdering.precedes(lhs.displayName, rhs.displayName)
        }
    }

    /// Cache for `codexDisplayName(forBaseModel:)` — the function is pure so results
    /// can be reused across all renders without any invalidation logic.
    private static let _codexDisplayNameCacheLock = NSLock()
    private static var _codexDisplayNameCache: [String: String] = [:]

    private static func codexDisplayName(forBaseModel rawModel: String) -> String {
        _codexDisplayNameCacheLock.lock()
        if let cached = _codexDisplayNameCache[rawModel] {
            _codexDisplayNameCacheLock.unlock()
            return cached
        }
        _codexDisplayNameCacheLock.unlock()

        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawModel }
        let normalized = trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let tokens = normalized.split(separator: " ").map { token -> String in
            let value = String(token)
            let lower = value.lowercased()
            switch lower {
            case "gpt": return "GPT"
            case "codex": return "Codex"
            case "openai": return "OpenAI"
            case "max": return "Max"
            default:
                if lower.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil {
                    return value
                }
                return lower.capitalized
            }
        }
        var output = tokens.joined(separator: " ")
        output = output.replacingOccurrences(
            of: "(?i)\\bGPT ([0-9]+(?:\\.[0-9]+)*)\\b",
            with: "GPT-$1",
            options: .regularExpression
        )

        _codexDisplayNameCacheLock.lock()
        _codexDisplayNameCache[rawModel] = output
        _codexDisplayNameCacheLock.unlock()

        return output
    }

    /// Moves a Codex chat off an effort scoped to one chat, to the effort a run started without one
    /// would use. The visible controls change only when the chat is the current tab.
    func dropEffortScopedToOneChat(from session: AgentTabSession) {
        guard session.selectedAgent == .codexExec,
              CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)?.isScopedToOneChat == true
        else { return }
        normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
    }

    func normalizeCodexSelectionForSession(
        _ session: AgentTabSession,
        preservingExplicitEffort: Bool
    ) {
        guard session.selectedAgent == .codexExec else {
            session.selectedReasoningEffortRaw = nil
            if session.tabID == viewModel?.currentTabID {
                viewModel?.applyCodexSelectionToBindings(
                    modelRaw: session.selectedModelRaw,
                    reasoningEffortRaw: nil
                )
            }
            return
        }

        let parsed = CodexModelSpecifier(raw: session.selectedModelRaw)
        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: session.selectedModelRaw)
        let explicitEffort = preservingExplicitEffort
            ? CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)
            : nil
        let parsedEffort = parsed.reasoningEffort
        let options = reasoningEffortOptions(forModelRaw: normalizedModel, agentKind: .codexExec)
        let defaultEffort = defaultReasoningEffort(forModelRaw: normalizedModel, agentKind: .codexExec)
        let lastUsed = lastUsedReasoningEffort(
            forModelRaw: normalizedModel,
            validOptions: options,
            includeGlobalFallback: preservingExplicitEffort
        )
        let chosenEffort: CodexReasoningEffort? = {
            guard !options.isEmpty else { return nil }
            if let explicitEffort, options.contains(explicitEffort) {
                return explicitEffort
            }
            if let parsedEffort, options.contains(parsedEffort) {
                return parsedEffort
            }
            if let lastUsed, options.contains(lastUsed) {
                return lastUsed
            }
            if let defaultEffort, options.contains(defaultEffort) {
                return defaultEffort
            }
            if options.contains(.medium) {
                return .medium
            }
            return options.first
        }()

        session.selectedModelRaw = normalizedModel
        session.selectedReasoningEffortRaw = chosenEffort?.rawValue

        if session.tabID == viewModel?.currentTabID {
            viewModel?.applyCodexSelectionToBindings(
                modelRaw: normalizedModel,
                reasoningEffortRaw: chosenEffort?.rawValue
            )
        }
    }

    func restoreCodexSelection(
        from agentSession: AgentSession,
        session: AgentTabSession
    ) {
        guard session.selectedAgent == .codexExec,
              let modelRaw = agentSession.agentModel,
              !modelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        let parsed = CodexModelSpecifier(raw: modelRaw)
        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: modelRaw)
        session.selectedModelRaw = normalizedModel
        session.selectedReasoningEffortRaw =
            CodexReasoningEffort.parse(agentSession.agentReasoningEffort)?.rawValue
                ?? parsed.reasoningEffort?.rawValue
    }

    func restoreCodexMetadata(
        from agentSession: AgentSession,
        session: AgentTabSession
    ) {
        session.codexConversationID = agentSession.codexConversationID
        session.codexRolloutPath = agentSession.codexRolloutPath
        session.providerCleanupHandle = agentSession.resolvedProviderCleanupHandle
        session.codexModel = agentSession.codexModel
        session.codexReasoningEffort = agentSession.codexReasoningEffort
        session.codexContextUsage = AgentContextUsage(
            modelContextWindow: agentSession.codexContextWindow,
            lastTotalTokens: agentSession.codexLastTotalTokens,
            totalTotalTokens: agentSession.codexTotalTotalTokens
        )
        viewModel?.refreshCodexContextUsageSnapshot(for: session)
        if session.selectedAgent == .codexExec {
            session.codexNeedsReconnect = agentSession.codexConversationID != nil || agentSession.codexRolloutPath != nil
            reconcilePersistedCodexCommandStatusIfNeeded(session: session)
        }
    }

    func applyCodexPersistence(
        from session: AgentTabSession,
        to agentSession: inout AgentSession
    ) {
        agentSession.codexConversationID = session.codexConversationID
        agentSession.codexRolloutPath = session.codexRolloutPath
        agentSession.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue,
            explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        agentSession.codexModel = session.codexModel
        agentSession.codexReasoningEffort = session.codexReasoningEffort
        agentSession.codexContextWindow = session.codexContextUsage?.modelContextWindow
        agentSession.codexLastTotalTokens = session.codexContextUsage?.lastTotalTokens
        agentSession.codexTotalTotalTokens = session.codexContextUsage?.totalTotalTokens
    }

    func nativeSlashCommand(named name: String, session: AgentTabSession) -> NativeSlashCommand? {
        guard session.selectedAgent == .codexExec else { return nil }
        return NativeSlashCommand(rawValue: name.lowercased())
    }

    func nativeSlashCommandSuggestions(
        for session: AgentTabSession,
        query: String,
        limit: Int
    ) -> [MentionSuggestion] {
        guard session.selectedAgent == .codexExec else { return [] }
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return NativeSlashCommand.allCases
            .filter { shouldShowNativeSlashCommand($0, session: session) }
            .filter { normalizedQuery.isEmpty || $0.rawValue.hasPrefix(normalizedQuery) }
            .prefix(limit)
            .map { command in
                MentionSuggestion(
                    displayName: "/\(command.rawValue)",
                    relativePath: command.rawValue,
                    kind: .skill,
                    subtitle: command.subtitle
                )
            }
    }

    func nativeSlashCommandAvailabilityMessage(
        _ command: NativeSlashCommand,
        session: AgentTabSession
    ) -> String? {
        nativeSlashCommandAvailabilityMessage(command, argumentsText: "", session: session)
    }

    func nativeSlashCommandAvailabilityMessage(
        _ command: NativeSlashCommand,
        argumentsText: String,
        session: AgentTabSession,
        effectiveRunState: AgentSessionRunState? = nil
    ) -> String? {
        let runState = effectiveRunState ?? session.runState
        guard session.selectedAgent == .codexExec else {
            return "Native Codex slash commands are only available in Codex agent sessions."
        }
        if hasCodexStartupClaim(for: session) {
            return Self.startupInProgressSlashCommandMessage
        }
        switch command {
        case .compact:
            // A message on its way to Codex would be queued behind the compaction, which never runs
            // what is queued behind it.
            guard !runState.isActive, !session.hasCodexSendInFlight else {
                return Self.compactDuringTurnMessage
            }
            guard hasKnownCodexThread(session) else {
                return "Start a Codex conversation before using /compact."
            }
            return nil
        case .computerUse:
            guard CodexComputerUseWorkflow.isEnabled else {
                return CodexComputerUseWorkflow.disabledMessage
            }
            guard !runState.isActive || runState == .waitingForUser else {
                return "Wait for the current Codex turn to finish before starting a /computer-use workflow."
            }
            return nil
        case .goal:
            guard CodexGoalSupport.isEnabled else {
                return CodexGoalSupport.disabledMessage
            }
            if runState.isActive,
               session.codexController != nil,
               session.codexControllerFeatureState?.goalSupportEnabled == false
            {
                return "Codex goal support will be available after the current Codex turn finishes and reconnects."
            }
            switch Self.goalSlashAction(from: argumentsText) {
            case .setObjective:
                return nil
            case .show:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before using /goal."
            case .clear:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before clearing a goal."
            case .pause:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before pausing a goal."
            case .resume:
                return hasKnownCodexThread(session) ? nil : "Start a Codex conversation before resuming a goal."
            }
        }
    }

    private static let startupInProgressSlashCommandMessage =
        "Wait for Codex routing confirmation before using a native command."

    static let compactDuringTurnMessage = "Wait for the current Codex turn to finish before using /compact."
    private static let compactionRequestedMessage = "Requested Codex context compaction."

    /// Runs a control-plane command. `compactionID` names the `/compact` the session accepted; the
    /// compaction begins only while that record is still pending for the same chat. Returns nil when the
    /// result has no place in the chat any more: the compaction no longer belongs to it, the chat left
    /// Codex while the command ran, or the run's own error already says that Codex's process ended.
    func executeNativeSlashCommand(
        _ command: NativeSlashCommand,
        argumentsText: String,
        session: AgentTabSession,
        compactionID: UUID?,
        selectedWorkflowForGoal: AgentWorkflowDefinition? = nil,
        semanticRunStateForControlCommand: AgentSessionRunState? = nil
    ) async -> NativeSlashCommandExecutionResult? {
        let startedOnCodex = session.selectedAgent == .codexExec
        let result: NativeSlashCommandExecutionResult? = switch command {
        case .compact:
            await executeCompactSlashCommand(session: session, compactionID: compactionID)
        case .goal:
            await executeGoalSlashCommand(
                argumentsText: argumentsText,
                session: session,
                selectedWorkflow: selectedWorkflowForGoal,
                semanticRunState: semanticRunStateForControlCommand
            )
        case .computerUse:
            .failed("/computer-use starts a guided Codex turn and cannot be executed as a control-plane command.")
        }
        guard startedOnCodex, session.selectedAgent != .codexExec else { return result }
        // The chat switched to another provider meanwhile, and that conversation is gone. A new goal already
        // has its row in the chat, so the chat says what became of it.
        guard command == .goal, case .setObjective = Self.goalSlashAction(from: argumentsText) else { return nil }
        return .failed("The Codex goal has no effect, because the chat switched to another provider.")
    }

    private func executeCompactSlashCommand(
        session: AgentTabSession,
        compactionID: UUID?
    ) async -> NativeSlashCommandExecutionResult? {
        guard !session.wasCodexCompactionWithdrawn(compactionID) else { return nil }
        if let message = nativeSlashCommandAvailabilityMessage(.compact, session: session) {
            return .failed(message)
        }
        if session.codexController == nil, hasKnownCodexThread(session) {
            session.codexNeedsReconnect = true
        }
        let readiness = await ensureCodexNativeSession(
            session: session,
            allowMissingRolloutFallback: false
        )
        guard !session.wasCodexCompactionWithdrawn(compactionID) else { return nil }
        let controller: any CodexSessionControlling
        switch readiness {
        case let .ready(ready):
            controller = ready.controller
        case let .failed(failure):
            return .failed("Codex context compaction failed: \(failure.message)")
        case .cancelled:
            return .failed("Codex context compaction was cancelled before the Codex session was ready.")
        case .superseded:
            return .failed("Codex context compaction failed because the Codex session changed before it was ready.")
        case .startupInProgress:
            return .failed(Self.startupInProgressSlashCommandMessage)
        }
        guard controller.hasActiveThread else {
            return .failed("Start a Codex conversation before using /compact.")
        }
        // While the command waited for Codex, the tab can have closed or taken another chat, and a
        // run or a message can have started. None of them may be taken over by the compaction.
        guard let compactionID,
              viewModel?.sessions[session.tabID] === session,
              session.canBeginCodexCompaction(compactionID)
        else {
            return nil
        }
        if let message = nativeSlashCommandAvailabilityMessage(.compact, session: session) {
            return .failed(message)
        }
        // Availability requires an inactive session, so this is the previous run's result.
        let runStateBeforeCompaction = session.runState
        let compactionOwnership = beginCodexCompaction(session)
        do {
            try await controller.compactThread()
            return .succeeded(Self.compactionRequestedMessage)
        } catch {
            let message = "Codex context compaction failed: \(error.localizedDescription)"
            // The request can fail after the compaction was cancelled or replaced; the attempt that
            // now owns the session, and the result a cancellation committed, are not ours to undo.
            guard session.isCurrentRunAttemptForCurrentBinding(compactionOwnership) else {
                return .failed(message)
            }
            // Codex can start the compaction without answering its request, so after a timeout its
            // thread is read. The compaction goes on only when the read names a running turn, because
            // the completion of a turn without an ID couldn't be matched. An event that arrives during
            // the read makes its answer out of date. Otherwise the process is retired at once, so
            // neither the next message nor a late event can meet one that still compacts.
            if !hasCurrentCodexTurn(session),
               CodexAppServerClient.isTimeoutError(error),
               let currentController = session.codexController,
               Self.sameCodexControllerInstance(currentController, controller)
            {
                let progressGenerationBeforeRead = session.codexWatchdogState.progressGeneration
                let snapshot = try? await controller.readThreadSnapshot(
                    includeTurns: true,
                    timeout: codexRecoveryProbeTimeout
                )
                guard session.isCurrentRunAttemptForCurrentBinding(compactionOwnership) else {
                    return .failed(message)
                }
                if !hasCurrentCodexTurn(session) {
                    if let turnID = snapshot?.currentTurnID,
                       session.codexWatchdogState.progressGeneration == progressGenerationBeforeRead
                    {
                        _ = installAuthoritativeCodexTurnForStart(
                            turnID: turnID,
                            session: session,
                            sourceController: controller
                        )
                    } else {
                        _ = invalidateCodexControllerForReconnect(
                            session: session,
                            expectedController: controller,
                            source: "compaction-request-timed-out"
                        )
                    }
                }
            }
            // No message is admitted under this attempt, so a turn that Codex reports is the
            // compaction's, also when a replacement controller reports it and couldn't tell its kind.
            if hasCurrentCodexTurn(session) {
                return .succeeded(Self.compactionRequestedMessage)
            }
            // Nothing else would end the attempt, and it would refuse every message until Stop.
            resetTrackedCodexTurns(session)
            _ = session.endRunAttempt(ifCurrent: compactionOwnership, source: "codex.compaction.startFailed")
            viewModel?.setAgentRunActive(session.tabID, isActive: false)
            // A compaction that never started is not a run, so the previous run's result stands.
            session.runState = runStateBeforeCompaction
            updateCodexStallWatchdogState(for: session)
            setRunningStatus(nil, source: nil, session: session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.scheduleSave(for: session.tabID)
            return .failed(message)
        }
    }

    private func executeGoalSlashCommand(
        argumentsText: String,
        session: AgentTabSession,
        selectedWorkflow: AgentWorkflowDefinition?,
        semanticRunState: AgentSessionRunState?
    ) async -> NativeSlashCommandExecutionResult? {
        let effectiveRunState = semanticRunState ?? session.runState
        if let message = nativeSlashCommandAvailabilityMessage(
            .goal,
            argumentsText: argumentsText,
            session: session,
            effectiveRunState: effectiveRunState
        ) {
            return .failed(message)
        }
        if session.codexController == nil, hasKnownCodexThread(session) {
            session.codexNeedsReconnect = true
        }
        let joinedRun = effectiveRunState.isActive ? session.activeRunOwnership : nil
        let readiness = await ensureCodexNativeSession(
            session: session,
            deferReconnectForCurrentActiveTurn: effectiveRunState.isActive,
            semanticRunState: effectiveRunState,
            joinedRun: joinedRun
        )
        if runWasEndedByCodexProcessExit(joinedRun, in: session) {
            return nil
        }
        defer {
            scheduleCodexIdleShutdownIfNeeded(
                for: session,
                reason: "native-goal-command",
                effectiveRunState: effectiveRunState
            )
        }
        let controller: any CodexSessionControlling
        switch readiness {
        case let .ready(ready):
            controller = ready.controller
        case let .failed(failure):
            return .failed("Codex goal command failed: \(failure.message)")
        case .cancelled:
            return .failed("Codex goal command was cancelled before the Codex session was ready.")
        case .superseded:
            return .failed("Codex goal command failed because the Codex session changed before it was ready.")
        case .startupInProgress:
            return .failed(Self.startupInProgressSlashCommandMessage)
        }

        let action = Self.goalSlashAction(from: argumentsText)
        do {
            switch action {
            case .show:
                if let goal = try await controller.getThreadGoal() {
                    return .succeeded(Self.formatThreadGoal(goal))
                }
                return .succeeded("No Codex goal is set. Use /goal <objective> to set one.")
            case .clear:
                let cleared = try await controller.clearThreadGoal()
                return .succeeded(cleared ? "Cleared Codex goal." : "No Codex goal was set.")
            case .pause:
                let goal = try await controller.setThreadGoalStatus(.paused)
                return .succeeded("Paused Codex goal: \(Self.shortObjective(goal.objective))")
            case .resume:
                let goal = try await controller.setThreadGoalStatus(.active)
                return .succeeded("Resumed Codex goal: \(Self.shortObjective(goal.objective))")
            case let .setObjective(objective):
                let includeBuiltInCleanupGuidance = GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
                let composition: GoalObjectiveComposition
                switch Self.composeGoalObjective(
                    rawObjective: objective,
                    selectedWorkflow: selectedWorkflow,
                    includeBuiltInSessionCleanupGuidance: includeBuiltInCleanupGuidance
                ) {
                case let .success(value):
                    composition = value
                case let .failure(message):
                    return .failed(message)
                }
                _ = try await controller.setThreadGoalObjective(composition.objective)
                return .succeeded("Set Codex goal: \(Self.shortObjective(objective))")
            }
        } catch {
            return .failed("Codex goal command failed: \(error.localizedDescription)")
        }
    }

    private static func shortObjective(_ objective: String, limit: Int = 240) -> String {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let prefix = trimmed.prefix(max(0, limit - 1))
        return "\(prefix)…"
    }

    private static func formatThreadGoal(_ goal: CodexNativeSessionController.ThreadGoal) -> String {
        var lines = [
            "Current Codex goal:",
            goal.objective,
            "",
            "Status: \(displayName(for: goal.status))"
        ]
        if let tokenBudget = goal.tokenBudget {
            lines.append("Tokens: \(goal.tokensUsed)/\(tokenBudget)")
        } else {
            lines.append("Tokens used: \(goal.tokensUsed)")
        }
        return lines.joined(separator: "\n")
    }

    private static func displayName(for status: CodexNativeSessionController.ThreadGoalStatus) -> String {
        switch status {
        case .active:
            "Active"
        case .paused:
            "Paused"
        case .blocked:
            "Blocked"
        case .usageLimited:
            "Usage limited"
        case .budgetLimited:
            "Budget limited"
        case .complete:
            "Complete"
        }
    }

    func effectiveCodexSelection(
        for session: AgentTabSession
    ) -> (model: String?, reasoningEffort: String?, serviceTier: String?) {
        let parsed = CodexModelSpecifier(raw: session.selectedModelRaw)
        let normalizedModel = Self.normalizedCodexSelectionModelRaw(from: session.selectedModelRaw)
        let normalizedSpecifier = CodexModelSpecifier(raw: normalizedModel)
        let options = reasoningEffortOptions(forModelRaw: normalizedModel, agentKind: .codexExec)
        let defaultEffort = defaultReasoningEffort(forModelRaw: normalizedModel, agentKind: .codexExec)
        let explicitEffort = CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)
        let lastUsed = lastUsedReasoningEffort(
            forModelRaw: normalizedModel,
            validOptions: options,
            includeGlobalFallback: true
        )
        let chosenEffort: CodexReasoningEffort? = {
            guard !options.isEmpty else { return nil }
            if let explicitEffort, options.contains(explicitEffort) {
                return explicitEffort
            }
            if let parsedEffort = parsed.reasoningEffort, options.contains(parsedEffort) {
                return parsedEffort
            }
            if let lastUsed, options.contains(lastUsed) {
                return lastUsed
            }
            if let defaultEffort, options.contains(defaultEffort) {
                return defaultEffort
            }
            if options.contains(.medium) {
                return .medium
            }
            return options.first
        }()
        let model = normalizedSpecifier.appServerModelParam
        return (
            model,
            chosenEffort?.rawValue,
            normalizedSpecifier.appServerServiceTierParam
        )
    }

    /// Fails a compaction whose reconnect left neither a controller nor a process run ID, and returns
    /// whether it did. The compaction refuses every message, the stall watchdog needs a controller,
    /// and Stop in the composer needs the run ID, so nothing else would end it.
    func failCompactionLeftWithoutController(
        _ session: AgentTabSession,
        ownership: AgentRunOwnership,
        errorMessage: String
    ) async -> Bool {
        guard session.isCodexCompactionInFlight,
              session.activeRunOwnership == ownership,
              session.codexController == nil,
              session.runID == nil
        else { return false }
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "compaction-reconnect-failed",
            errorMessage: errorMessage,
            expectedOwnership: ownership
        )
        return true
    }

    /// Returns the attempt the compaction runs under.
    private func beginCodexCompaction(_ session: AgentTabSession) -> AgentRunOwnership {
        viewModel?.ensureRunServiceMaterializedForRunStart()
        let ownership = session.activeRunOwnership ?? session.beginRunAttempt(
            source: "codex.compaction",
            takesCurrentEpoch: false
        )
        session.attachCodexCompaction(to: ownership)
        session.codexPendingTurnKind = .compact
        session.runState = .running
        let now = Date()
        session.codexLastEventAt = now
        recordCodexWatchdogProgress(for: session, at: now)
        updateCodexStallWatchdogState(for: session)
        setRunningStatus("Compacting context…", source: .transport, session: session, urgent: true)
        viewModel?.setAgentRunActive(session.tabID, isActive: true)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.scheduleSave(for: session.tabID)
        return ownership
    }

    private func beginTrackedCodexUserTurn(_ session: AgentTabSession) {
        session.codexPendingTurnKind = .user
    }

    private func installAuthoritativeCodexTurnForStart(
        turnID: String?,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?
    ) -> AgentTabSession.CodexTurnKind? {
        guard let controller = sourceController ?? session.codexController,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller),
              let threadID = session.codexConversationID,
              let runAttemptID = session.activeRunAttemptID
        else {
            recordRejectedCodexTurnStart(
                reason: "missing_scope",
                eventTurnID: turnID,
                session: session
            )
            return nil
        }
        let kind = session.codexPendingTurnKind ?? .unknown
        let controllerInstanceID = ObjectIdentifier(controller)
        if let turnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            if let current = session.codexAuthoritativeActiveTurn,
               current.turnID == turnID,
               authoritativeCodexTurnIsCurrent(current, session: session)
            {
                session.codexPendingTurnKind = nil
                session.codexRoutingObservedTurnID = turnID
                return current.turnKind
            }
            let candidate = AgentTabSession.CodexAuthoritativeTurnIdentity(
                threadID: threadID,
                turnID: turnID,
                turnKind: kind,
                controllerInstanceID: controllerInstanceID,
                controllerGeneration: session.codexControllerGeneration,
                runID: session.runID,
                runAttemptID: runAttemptID
            )
            if let current = session.codexAuthoritativeActiveTurn {
                if let reconciliation = session.codexPendingSteerLifecycleReconciliation,
                   reconciliation.priorIdentity == current,
                   reconciliation.acceptedDispatchTurnID == turnID,
                   authoritativeCodexTurnIsCurrent(current, session: session)
                {
                    let reconciled = AgentTabSession.CodexAuthoritativeTurnIdentity(
                        threadID: current.threadID,
                        turnID: turnID,
                        turnKind: current.turnKind,
                        controllerInstanceID: current.controllerInstanceID,
                        controllerGeneration: current.controllerGeneration,
                        runID: current.runID,
                        runAttemptID: current.runAttemptID
                    )
                    rebindCodexFallbackBlockers(
                        from: codexFallbackBlockingTurn(for: current),
                        to: codexFallbackBlockingTurn(for: reconciled),
                        session: session
                    )
                    session.codexAuthoritativeActiveTurn = reconciled
                    session.codexPendingSteerLifecycleReconciliation = nil
                    session.codexPendingTurnKind = nil
                    session.codexRoutingObservedTurnID = turnID
                    return reconciled.turnKind
                }
                recordRejectedCodexTurnStart(
                    reason: "authoritative_identity_mismatch",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            session.codexAnonymousActiveTurn = nil
            session.codexAuthoritativeActiveTurn = candidate
            session.codexPendingTurnKind = nil
            session.codexRoutingObservedTurnID = turnID
            return kind
        }

        let candidate = AgentTabSession.CodexAnonymousTurnLiveness(
            threadID: threadID,
            turnKind: kind,
            controllerInstanceID: controllerInstanceID,
            controllerGeneration: session.codexControllerGeneration,
            runID: session.runID,
            runAttemptID: runAttemptID
        )
        guard session.codexAuthoritativeActiveTurn == nil else {
            recordRejectedCodexTurnStart(
                reason: "nil_id_with_authoritative_turn",
                eventTurnID: nil,
                session: session
            )
            return nil
        }
        if let current = session.codexAnonymousActiveTurn,
           current != candidate
        {
            recordRejectedCodexTurnStart(
                reason: "anonymous_identity_mismatch",
                eventTurnID: nil,
                session: session
            )
            return nil
        }
        session.codexAnonymousActiveTurn = candidate
        session.codexPendingTurnKind = nil
        return kind
    }

    private struct CorrelatedCodexTurnCompletion {
        let turnKind: AgentTabSession.CodexTurnKind
        let authoritativeIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?
    }

    private func correlatedCodexTurnKindForCompletion(
        turnID: String?,
        session: AgentTabSession
    ) -> CorrelatedCodexTurnCompletion? {
        if let turnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            guard let identity = session.codexAuthoritativeActiveTurn else {
                recordRejectedCodexTurnCompletion(
                    reason: "missing_authoritative_identity",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            guard authoritativeCodexTurnIsCurrent(identity, session: session) else {
                recordRejectedCodexTurnCompletion(
                    reason: "stale_authoritative_identity",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            let completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity
            if identity.turnID == turnID {
                completedIdentity = identity
            } else if let reconciliation = session.codexPendingSteerLifecycleReconciliation,
                      reconciliation.priorIdentity == identity,
                      reconciliation.acceptedDispatchTurnID == turnID
            {
                completedIdentity = .init(
                    threadID: identity.threadID,
                    turnID: turnID,
                    turnKind: identity.turnKind,
                    controllerInstanceID: identity.controllerInstanceID,
                    controllerGeneration: identity.controllerGeneration,
                    runID: identity.runID,
                    runAttemptID: identity.runAttemptID
                )
                rebindCodexFallbackBlockers(
                    from: codexFallbackBlockingTurn(for: identity),
                    to: codexFallbackBlockingTurn(for: completedIdentity),
                    session: session
                )
            } else {
                recordRejectedCodexTurnCompletion(
                    reason: "turn_id_mismatch",
                    eventTurnID: turnID,
                    session: session
                )
                return nil
            }
            session.codexAuthoritativeActiveTurn = nil
            session.codexPendingSteerLifecycleReconciliation = nil
            if session.codexRoutingObservedTurnID == identity.turnID
                || session.codexRoutingObservedTurnID == turnID
            {
                session.codexRoutingObservedTurnID = nil
            }
            return .init(
                turnKind: completedIdentity.turnKind,
                authoritativeIdentity: completedIdentity
            )
        }

        if let identity = session.codexAuthoritativeActiveTurn,
           session.codexAnonymousActiveTurn == nil,
           authoritativeCodexTurnIsCurrent(identity, session: session)
        {
            let blocker = codexFallbackBlockingTurn(for: identity)
            let queueDependsOnExactIdentity = session.codexFallbackQueue.contains {
                $0.blockingTurn == blocker
            } || session.codexFallbackDispatchInFlight?.blockingTurn == blocker
            guard !queueDependsOnExactIdentity else {
                recordRejectedCodexTurnCompletion(
                    reason: "nil_id_would_destroy_fifo_recovery",
                    eventTurnID: nil,
                    session: session
                )
                return nil
            }
            session.codexAuthoritativeActiveTurn = nil
            session.codexPendingSteerLifecycleReconciliation = nil
            if session.codexRoutingObservedTurnID == identity.turnID {
                session.codexRoutingObservedTurnID = nil
            }
            return .init(
                turnKind: identity.turnKind,
                authoritativeIdentity: identity
            )
        }
        if let anonymous = session.codexAnonymousActiveTurn,
           session.codexAuthoritativeActiveTurn == nil,
           anonymousCodexTurnIsCurrent(anonymous, session: session)
        {
            session.codexAnonymousActiveTurn = nil
            return .init(
                turnKind: anonymous.turnKind,
                authoritativeIdentity: nil
            )
        }
        recordRejectedCodexTurnCompletion(
            reason: "no_single_active_turn",
            eventTurnID: nil,
            session: session
        )
        return nil
    }

    private func authoritativeCodexTurnIsCurrent(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) -> Bool {
        guard let controller = session.codexController else { return false }
        return identity.threadID == session.codexConversationID
            && identity.controllerInstanceID == ObjectIdentifier(controller)
            && identity.controllerGeneration == session.codexControllerGeneration
            && identity.runID == session.runID
            && identity.runAttemptID == session.activeRunAttemptID
    }

    private func anonymousCodexTurnIsCurrent(
        _ identity: AgentTabSession.CodexAnonymousTurnLiveness,
        session: AgentTabSession
    ) -> Bool {
        guard let controller = session.codexController else { return false }
        return identity.threadID == session.codexConversationID
            && identity.controllerInstanceID == ObjectIdentifier(controller)
            && identity.controllerGeneration == session.codexControllerGeneration
            && identity.runID == session.runID
            && identity.runAttemptID == session.activeRunAttemptID
    }

    private static func nonBlankTurnID(_ turnID: String?) -> String? {
        guard let turnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines), !turnID.isEmpty else { return nil }
        return turnID
    }

    /// The turn that Codex named on the current connection and that the current run still tracks.
    private func currentNamedCodexTurnID(_ session: AgentTabSession) -> String? {
        guard let identity = session.codexAuthoritativeActiveTurn,
              authoritativeCodexTurnIsCurrent(identity, session: session)
        else { return nil }
        return Self.nonBlankTurnID(identity.turnID)
    }

    /// Whether Codex reported a turn, with or without an ID, that the current run still tracks.
    private func hasCurrentCodexTurn(_ session: AgentTabSession) -> Bool {
        if let identity = session.codexAuthoritativeActiveTurn {
            return authoritativeCodexTurnIsCurrent(identity, session: session)
        }
        if let anonymous = session.codexAnonymousActiveTurn {
            return anonymousCodexTurnIsCurrent(anonymous, session: session)
        }
        return false
    }

    private func recordRejectedCodexTurnStart(
        reason: String,
        eventTurnID: String?,
        session: AgentTabSession
    ) {
        #if DEBUG
            AgentModePerfDiagnostics.increment(
                "codex.turn_start.rejected.\(reason)",
                tabID: session.tabID
            )
            AgentModePerfDiagnostics.event(
                "codex.turnStartRejected",
                tabID: session.tabID,
                fields: [
                    "reason": reason,
                    "eventTurnID": eventTurnID ?? "nil",
                    "authoritativeTurnID": session.codexAuthoritativeActiveTurn?.turnID ?? "nil"
                ]
            )
        #endif
    }

    private func recordRejectedCodexTurnCompletion(
        reason: String,
        eventTurnID: String?,
        session: AgentTabSession
    ) {
        #if DEBUG
            AgentModePerfDiagnostics.increment(
                "codex.turn_completion.rejected.\(reason)",
                tabID: session.tabID
            )
            AgentModePerfDiagnostics.event(
                "codex.turnCompletionRejected",
                tabID: session.tabID,
                fields: [
                    "reason": reason,
                    "eventTurnID": eventTurnID ?? "nil",
                    "currentTurnID": session.codexAuthoritativeActiveTurn?.turnID ?? "nil"
                ]
            )
        #endif
    }

    private func markCodexContextCompacted(_ session: AgentTabSession) {
        session.contextCompactedAt = Date()
        viewModel?.refreshCodexContextUsageSnapshot(for: session)
        session.isDirty = true
        viewModel?.requestUIRefresh(tabID: session.tabID)
        viewModel?.scheduleSave(for: session.tabID)
    }

    private func resetTrackedCodexTurns(_ session: AgentTabSession) {
        session.codexPendingTurnKind = nil
        session.codexAuthoritativeActiveTurn = nil
        session.codexAnonymousActiveTurn = nil
        session.codexRoutingObservedTurnID = nil
        session.codexPendingSteerLifecycleReconciliation = nil
    }

    /// A steer the server accepted into a different turn already delivered the
    /// user's input, so this rebinds lifecycle identity without resending.
    private func reconcileAcceptedCodexSteerMismatch(
        from identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        retryTurnID: String?,
        acceptedTurnID: String,
        controller: any CodexSessionControlling,
        session: AgentTabSession
    ) async {
        guard let prior = session.codexAuthoritativeActiveTurn,
              prior == identity || prior.turnID == retryTurnID,
              authoritativeCodexTurnIsCurrent(prior, session: session)
        else { return }
        // A start event may already have consumed the provisional move to the retry target.
        let reconciliation = AgentTabSession.CodexPendingSteerLifecycleReconciliation(
            priorIdentity: prior,
            acceptedDispatchTurnID: acceptedTurnID
        )
        if prior.turnID != acceptedTurnID {
            session.codexPendingSteerLifecycleReconciliation = reconciliation
        }
        guard identity.turnID != acceptedTurnID else { return }
        let prepared = await controller.prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
            expectedCurrentTurnID: identity.turnID,
            acceptedDispatchTurnID: acceptedTurnID
        )
        if !prepared {
            logCodex(
                "[AgentModeVM] sendCodexNativeMessage: controller lifecycle authority unavailable for accepted steer turn=\(acceptedTurnID); relying on session-level reconciliation"
            )
        }
        if session.codexPendingSteerLifecycleReconciliation == reconciliation,
           authoritativeCodexTurnIsCurrent(identity, session: session),
           session.codexAuthoritativeActiveTurn != prior
        {
            session.codexPendingSteerLifecycleReconciliation = nil
        }
    }

    private func codexFallbackBlockingTurn(
        for identity: AgentTabSession.CodexAuthoritativeTurnIdentity
    ) -> AgentTabSession.CodexFallbackBlockingTurn {
        .init(
            threadID: identity.threadID,
            turnID: identity.turnID,
            controllerInstanceID: identity.controllerInstanceID,
            controllerGeneration: identity.controllerGeneration,
            runID: identity.runID,
            runAttemptID: identity.runAttemptID
        )
    }

    private func recoverableCodexFallbackBlockingTurn(
        session: AgentTabSession
    ) -> AgentTabSession.CodexFallbackBlockingTurn? {
        if let identity = session.codexAuthoritativeActiveTurn {
            return codexFallbackBlockingTurn(for: identity)
        }
        // An owner turn that has been accepted but has not yet reached its lifecycle start
        // still owns the thread, so anything queued in that window belongs behind it.
        if let hookGateOwnerBlocker = session.codexFallbackHookGateOwnerBlocker {
            return hookGateOwnerBlocker
        }
        guard let inFlight = session.codexFallbackDispatchInFlight else {
            return nil
        }
        switch inFlight.state {
        case .dispatching, .awaitingLifecycleStart, .lifecycleStarted:
            return inFlight.blockingTurn
        case .queued, .eligibleForSuccessor:
            return nil
        }
    }

    private func fallbackSubmissionContext(
        _ context: AgentTabSession.CodexFallbackSubmissionContext?,
        session: AgentTabSession,
        text: String,
        images: [AgentImageAttachment]
    ) -> AgentTabSession.CodexFallbackSubmissionContext {
        context ?? .init(
            delivery: .init(session, viewModel: viewModel),
            providerText: text,
            images: images,
            taggedFileAttachments: [],
            draftText: text,
            optimisticUserItemID: nil,
            origin: .manual,
            dispatchTicket: nil
        )
    }

    func detachCodexFallbackAttachmentReservation(
        _ reservationID: UUID?,
        session: AgentTabSession
    ) {
        guard let reservationID else { return }
        switch session.attachmentTurnState {
        case .idle:
            return
        case let .reserved(storedID, _), let .consumed(storedID, _):
            guard storedID == reservationID else { return }
            session.attachmentTurnState = .idle
        }
    }

    private func enqueueCodexFallback(
        session: AgentTabSession,
        context: AgentTabSession.CodexFallbackSubmissionContext?,
        text: String,
        images: [AgentImageAttachment],
        selection: (model: String?, reasoningEffort: String?, serviceTier: String?),
        attachmentReservationID: UUID?,
        reason: CodexTurnFallbackDecision,
        controller: any CodexSessionControlling
    ) -> NativeSendOutcome {
        guard let threadID = session.codexConversationID,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID
        else {
            return .stale(reason: "Codex could not queue fallback delivery because its run lineage changed.")
        }
        let submission = fallbackSubmissionContext(context, session: session, text: text, images: images)
        if session.codexFallbackQueue.contains(where: { $0.id == submission.queueID })
            || session.codexFallbackDispatchInFlight?.id == submission.queueID
        {
            return .queuedFallback(queueID: submission.queueID, reason: reason)
        }
        let entry = AgentTabSession.CodexFallbackQueueEntry(
            delivery: submission.delivery,
            providerText: submission.providerText,
            images: submission.images,
            taggedFileAttachments: submission.taggedFileAttachments,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
            serviceTier: selection.serviceTier,
            attachmentReservationID: attachmentReservationID,
            optimisticUserItemID: submission.optimisticUserItemID,
            draftText: submission.draftText,
            origin: submission.origin,
            fallbackReason: reason,
            originThreadID: threadID,
            originControllerInstanceID: ObjectIdentifier(controller),
            originControllerGeneration: session.codexControllerGeneration,
            originRunID: runID,
            originRunAttemptID: runAttemptID,
            blockingTurn: recoverableCodexFallbackBlockingTurn(session: session),
            state: .queued
        )
        detachCodexFallbackAttachmentReservation(attachmentReservationID, session: session)
        session.codexFallbackQueue.append(entry)
        submission.delivery.state = .queued
        if case let .mcp(attemptID) = submission.origin {
            session.codexSteerAckTracker.resolve(
                attemptID: attemptID,
                state: .durablyQueued(queueID: submission.queueID)
            )
        } else if let context = session.mcpControlContext {
            Task { @MainActor [weak viewModel, weak session] in
                guard let viewModel, let session, submission.delivery.matches(session),
                      session.activeRunAttemptID == runAttemptID, session.runState.isActive,
                      session.mcpControlContext == context else { return }
                await viewModel.signalCodexInstructionDelivered(for: session)
            }
        }
        session.isDirty = true
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.scheduleSave(for: session.tabID)
        if case .noActiveTurn = reason {
            scheduleCodexFallbackIdlePump(session: session, queueID: submission.queueID)
        }
        return .queuedFallback(queueID: submission.queueID, reason: reason)
    }

    private func scheduleCodexFallbackIdlePump(
        session: AgentTabSession,
        queueID: UUID
    ) {
        guard session.codexFallbackPumpTask == nil else { return }
        session.codexFallbackPumpTask = Task { @MainActor [weak self, weak session] in
            // Whoever cancels this task clears the slot, and another task can be in it by now.
            defer {
                if !Task.isCancelled {
                    session?.codexFallbackPumpTask = nil
                }
            }
            guard let self, let session else { return }
            await pumpCodexFallbackIfAuthoritativelyIdle(session: session, queueID: queueID)
        }
    }

    private func pumpCodexFallbackIfAuthoritativelyIdle(
        session: AgentTabSession,
        queueID: UUID
    ) async {
        var retryDelayNanos: UInt64 = 100_000_000
        while !Task.isCancelled {
            guard session.codexFallbackDispatchInFlight == nil,
                  // An accepted owner turn owns the queue until its lifecycle resolves, and
                  // resolving it releases or abandons these entries through the lifecycle
                  // paths. Polling the thread in the meantime can only reach a wrong answer.
                  session.codexFallbackHookGateOwnerBlocker == nil,
                  let head = session.codexFallbackQueue.first,
                  head.id == queueID,
                  head.state == .queued,
                  case .noActiveTurn = head.fallbackReason,
                  let controller = session.codexController,
                  ObjectIdentifier(controller) == head.originControllerInstanceID,
                  session.codexControllerGeneration == head.originControllerGeneration,
                  session.codexConversationID == head.originThreadID,
                  session.runID == head.originRunID,
                  session.activeRunAttemptID == head.originRunAttemptID
            else { return }
            let observedBlockingTurn = head.blockingTurn
            let observedHookGateGeneration = session.codexHookGateGeneration
            do {
                let snapshot = try await controller.readThreadSnapshot(includeTurns: true, timeout: 2)
                // Reading the snapshot suspends, so the answer only describes a queue that is
                // still exactly as it was when the read was issued. A blocker installed or
                // rebound in that window refers to a turn the read never saw, and an owner
                // turn that has been accepted may not have reached the thread yet — neither
                // can be retired by this answer, so both send the pump back around.
                if snapshot.conversationID == head.originThreadID,
                   snapshot.runtimeStatus == .idle,
                   snapshot.currentTurnID == nil,
                   snapshot.activeTurnIDs.isEmpty,
                   session.codexFallbackDispatchInFlight == nil,
                   session.codexFallbackHookGateOwnerBlocker == nil,
                   session.codexHookGateGeneration == observedHookGateGeneration,
                   let currentHead = session.codexFallbackQueue.first,
                   currentHead.id == queueID,
                   currentHead.state == .queued,
                   currentHead.blockingTurn == observedBlockingTurn
                {
                    if let observedBlockingTurn,
                       session.codexAuthoritativeActiveTurn?.turnID == observedBlockingTurn.turnID
                    {
                        session.codexAuthoritativeActiveTurn = nil
                    }
                    session.codexAnonymousActiveTurn = nil
                    // Dropping the proven-finished blocker is what lets the claim path — which
                    // refuses a still-blocked head — take the head, and clearing by value keeps
                    // the rest of the queue on one shared blocker so the head's own lifecycle
                    // start rebinds them onto the turn it opens.
                    clearCodexFallbackBlockers(matching: observedBlockingTurn, session: session)
                    _ = await dispatchCodexFallbackHead(
                        session: session,
                        expectedQueueID: queueID,
                        beginsSuccessorAttempt: false
                    )
                    return
                }
            } catch {
                // Snapshot failures are transient; keep one bounded-backoff pump for this head.
            }
            try? await Task.sleep(nanoseconds: retryDelayNanos)
            retryDelayNanos = min(retryDelayNanos * 2, 1_000_000_000)
        }
    }

    private func activateCodexFallbackAttachmentReservation(
        _ entry: AgentTabSession.CodexFallbackQueueEntry,
        session: AgentTabSession
    ) -> Bool {
        guard !entry.images.isEmpty else { return true }
        guard let reservationID = entry.attachmentReservationID, case .idle = session.attachmentTurnState else { return false }
        session.attachmentTurnState = .reserved(
            reservationID: reservationID,
            attachments: entry.images
        )
        return true
    }

    private func claimCodexFallbackHead(
        session: AgentTabSession,
        expectedQueueID: UUID,
        beginsSuccessorAttempt: Bool
    ) -> AgentTabSession.CodexFallbackQueueEntry? {
        guard session.codexFallbackDispatchInFlight == nil,
              var head = session.codexFallbackQueue.first,
              head.id == expectedQueueID, head.delivery.matches(session),
              let controller = session.codexController,
              ObjectIdentifier(controller) == head.originControllerInstanceID,
              session.codexControllerGeneration == head.originControllerGeneration,
              session.codexConversationID == head.originThreadID,
              session.runID == head.originRunID
        else { return nil }
        if beginsSuccessorAttempt {
            guard !session.runState.isActive else { return nil }
        } else {
            guard session.activeRunAttemptID == head.originRunAttemptID else { return nil }
            // A bound entry is releasable only through the successor path, which claims it
            // against the completion of the exact turn it is bound to. Claiming it here would
            // start a second turn while that turn is still running.
            guard head.blockingTurn == nil else { return nil }
        }
        guard activateCodexFallbackAttachmentReservation(head, session: session) else { return nil }
        if beginsSuccessorAttempt {
            let run = session.beginRunAttempt(source: "codex.fallback.successor")
            session.codexFallbackSuccessor = (head.id, run.attemptID)
        }
        _ = session.codexFallbackQueue.removeFirst()
        head.state = .dispatching
        session.codexFallbackDispatchInFlight = head
        session.runState = .running
        if beginsSuccessorAttempt {
            session.mcpFollowUpRunPending = false
        }
        viewModel?.setAgentRunActive(session.tabID, isActive: true)
        viewModel?.publishMCPStateChange(for: session)
        beginTrackedCodexUserTurn(session)
        let dispatchStartedAt = Date()
        session.codexLastEventAt = dispatchStartedAt
        recordCodexWatchdogProgress(for: session, at: dispatchStartedAt)
        updateCodexStallWatchdogState(for: session)
        setRunningStatus("Sending queued message…", source: .transport, session: session, urgent: true)
        return head
    }

    @discardableResult
    private func dispatchCodexFallbackHead(
        session: AgentTabSession,
        expectedQueueID: UUID,
        beginsSuccessorAttempt: Bool
    ) async -> Bool {
        guard let queuedHead = session.codexFallbackQueue.first,
              queuedHead.id == expectedQueueID,
              let controller = session.codexController,
              ObjectIdentifier(controller) == queuedHead.originControllerInstanceID
        else {
            return false
        }
        let hookGateDispatchOwnerToken: UUID?
        do {
            hookGateDispatchOwnerToken = try await gateFirstTurnForCodexHooks(
                session: session,
                controller: controller
            )
        } catch {
            return false
        }
        var dispatched = false
        defer {
            if let hookGateDispatchOwnerToken {
                session.finishCodexHookGateOwnerDispatch(
                    token: hookGateDispatchOwnerToken,
                    succeeded: dispatched
                )
            }
        }
        guard let head = claimCodexFallbackHead(
            session: session,
            expectedQueueID: expectedQueueID,
            beginsSuccessorAttempt: beginsSuccessorAttempt
        ) else {
            return false
        }
        dispatched = await dispatchClaimedCodexFallback(head, session: session, ownership: session.activeRunOwnership)
        return true
    }

    @discardableResult
    private func dispatchClaimedCodexFallback(
        _ head: AgentTabSession.CodexFallbackQueueEntry,
        session: AgentTabSession,
        ownership: AgentRunOwnership?
    ) async -> Bool {
        func ownsDispatch() -> Bool {
            guard let ownership else { return false }
            return session.codexFallbackDispatchInFlight?.id == head.id && head.delivery.matches(session)
                && session.isCurrentRunAttemptForCurrentBinding(ownership, expectedRunID: head.originRunID)
        }
        defer {
            if session.codexFallbackDispatchInFlight?.id == head.id, !ownsDispatch() {
                session.codexFallbackDispatchInFlight = nil
                detachCodexFallbackAttachmentReservation(head.attachmentReservationID, session: session)
            }
        }
        guard ownsDispatch() else { return false }
        guard !Task.isCancelled, let controller = session.codexController,
              session.codexControllerGeneration == head.originControllerGeneration,
              session.codexConversationID == head.originThreadID,
              ObjectIdentifier(controller) == head.originControllerInstanceID
        else {
            await failCodexFallbackDispatch(session: session)
            return false
        }
        do {
            updateCodexStallWatchdogState(for: session)
            detachCodexFallbackAttachmentReservation(head.attachmentReservationID, session: session)
            head.delivery.state = .uncertain
            _ = try await controller.startUserTurn(
                text: head.providerText,
                images: head.images,
                model: head.model,
                reasoningEffort: head.reasoningEffort,
                serviceTier: head.serviceTier
            )
            head.delivery.state = .accepted
            guard ownsDispatch(), var inFlight = session.codexFallbackDispatchInFlight,
                  session.codexController.map(ObjectIdentifier.init) == head.originControllerInstanceID
            else { return true }
            if case .lifecycleStarted = inFlight.state {
                session.codexFallbackDispatchInFlight = nil
            } else {
                inFlight.state = .awaitingLifecycleStart
                session.codexFallbackDispatchInFlight = inFlight
            }
            await applySuccessfulCodexNativeSend(
                for: session,
                attachments: head.images,
                attachmentReservationID: head.attachmentReservationID
            )
            if let ownership, session.isCurrentRunAttemptForCurrentBinding(ownership) {
                session.recordRunProgress(
                    ownership: ownership,
                    kind: .stageTransition,
                    stage: .running
                )
            }
            return true
        } catch {
            if head.delivery.matches(session), session.codexConversationID == head.originThreadID {
                let message = "Codex may have received this message. \(error.localizedDescription)"
                viewModel?.reportCodexDeliveryIssue(message, after: head.optimisticUserItemID, in: session)
            }
            guard ownsDispatch() else { return false }
            await failCodexFallbackDispatch(session: session)
            return false
        }
    }

    private func failCodexFallbackDispatch(session: AgentTabSession) async {
        session.codexPendingTurnKind = nil
        abandonCodexFallbackQueue(session: session, reason: "Codex cancelled the queued follow-ups.")
        if session.activeRunOwnership != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "fallback-dispatch-failed",
                errorMessage: nil,
                notifyOnCompleted: false
            )
        } else {
            session.runState = .failed
            viewModel?.setAgentRunActive(session.tabID, isActive: false)
        }
    }

    private enum CodexFallbackAbandonmentMode: Equatable {
        case restoreInput
        case discardInput
    }

    /// Withdraws `batch` before its first follow-up is sent, without waiting for the publication that
    /// it waits for. Returns false and changes nothing if the queue holds anything else.
    func withdrawFollowUps(_ batch: AgentTabSession.CodexFollowUpBatch, from session: AgentTabSession) -> Bool {
        guard session.codexFollowUpsAwaitingPublication == batch else { return false }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled before it was sent.",
            // A start admitted since needs the flag for itself.
            lowersPendingFlag: !session.hasPendingStartup
        )
        return true
    }

    private func abandonCodexFallbackQueue(
        session: AgentTabSession,
        reason: String,
        mode: CodexFallbackAbandonmentMode = .restoreInput,
        lowersPendingFlag: Bool = true
    ) {
        session.codexFallbackPumpTask?.cancel()
        session.codexFallbackPumpTask = nil
        session.codexFallbackSuccessorRetryTask?.cancel()
        session.codexFallbackSuccessorRetryTask = nil
        // A start that owns the flag loses its message when the flag drops.
        if lowersPendingFlag, session.mcpPendingStartOwner == nil {
            session.mcpFollowUpRunPending = false
        }
        session.codexFallbackHookGateOwnerBlocker = nil
        var entries = session.codexFallbackQueue
        session.codexFallbackQueue.removeAll()
        if let head = session.codexFallbackDispatchInFlight {
            session.codexFallbackDispatchInFlight = nil
            detachCodexFallbackAttachmentReservation(head.attachmentReservationID, session: session)
            entries.insert(head, at: 0)
        }
        let originalItems = session.items
        let current = entries.filter { entry in
            entry.delivery.matches(session) && (entry.optimisticUserItemID.map { id in
                originalItems.contains { $0.id == id }
            } ?? true)
        }
        let queued = current.filter { $0.delivery.state == .queued }
        viewModel?.withdrawUnsentCodexRequests(Set(queued.compactMap(\.optimisticUserItemID)), from: session)
        for entry in current {
            if case let .mcp(attemptID) = entry.origin {
                session.codexSteerAckTracker.markStale(attemptID: attemptID, reason: reason)
            }
            // The agent that sent it was told that it's queued, so the chat keeps what wasn't sent.
            if entry.delivery.state == .queued, entry.origin.isMCP, mode == .restoreInput {
                let message = "\(reason) This message wasn't sent:\n\(entry.draftText)"
                viewModel?.reportCodexDeliveryIssue(message, after: entry.optimisticUserItemID, in: session, originalItems: originalItems)
            }
        }
        if mode == .restoreInput {
            returnQueuedCodexFallbacksToComposer(queued, session: session, reason: reason)
        }
        // The composer shows why a message came back only while its tab is on screen.
        if mode == .restoreInput, viewModel?.currentTabID != session.tabID, let typed = queued.last(where: { !$0.origin.isMCP }) {
            viewModel?.reportCodexDeliveryIssue(reason, after: typed.optimisticUserItemID, in: session, originalItems: originalItems)
        }
        viewModel?.publishMCPStateChange(for: session)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.scheduleSave(for: session.tabID)
    }

    /// Returns every message that Codex doesn't have, because the chat is about to be dropped. Those
    /// still on their way are newer than the queue, so they go back first and end up below it. The
    /// errors about `agent_run` messages come last, or one could pass for the reply to a queued message.
    func returnMessagesBeforeDrop(_ session: AgentTabSession) {
        let hadRows = !session.items.isEmpty
        // The run can still end by itself, and must not delete an image that goes back here.
        session.attachmentTurnState = .idle
        session.codexDispatchSerialGate.takeMessagesBeforeDrop()
        if !session.codexFallbackQueue.isEmpty || session.codexFallbackDispatchInFlight != nil {
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-up was cancelled with the active run."
            )
        }
        session.codexDispatchSerialGate.reportAllStoppedSteers()
        // The archive doesn't list a chat without rows, and the message box would be out of reach.
        if hadRows, session.items.isEmpty, let unsent = session.unsentMessage {
            session.appendItem(.unsentMessageNote(
                text: unsent.text,
                fileNames: unsent.images.map(\.displayName) + unsent.taggedFiles.map(\.relativePath),
                sequenceIndex: session.nextSequenceIndex
            ))
        }
    }

    /// Returns every typed entry in one step, in the order they were queued, above newer typing. The
    /// attachments of all entries go with them.
    private func returnQueuedCodexFallbacksToComposer(
        _ entries: [AgentTabSession.CodexFallbackQueueEntry],
        session: AgentTabSession,
        reason: String
    ) {
        let typedEntries = entries.filter { !$0.origin.isMCP }
        var imageIDs = Set<UUID>()
        var paths = Set<String>()
        let images = entries.flatMap(\.images).filter { imageIDs.insert($0.id).inserted }
        let taggedFiles = entries.flatMap(\.taggedFileAttachments).filter { paths.insert($0.relativePath).inserted }
        guard !typedEntries.isEmpty || !images.isEmpty || !taggedFiles.isEmpty else { return }
        viewModel?.restoreRejectedManualSubmissionComposerState(
            tabID: session.tabID,
            session: session,
            draftText: typedEntries.reversed().reduce("") { text, entry in
                AgentComposerDraftRestorationReducer.compose(restoredText: entry.draftText, above: text)
            },
            images: images,
            taggedFiles: taggedFiles,
            selectedWorkflow: nil,
            selectedWorkflowMutationGeneration: nil,
            message: reason
        )
    }

    func handleMCPControlReset(
        for session: AgentTabSession,
        reason: String
    ) {
        guard session.codexFallbackSuccessorRetryTask != nil
            || !session.codexFallbackQueue.isEmpty
            || session.codexFallbackDispatchInFlight != nil
        else {
            return
        }
        abandonCodexFallbackQueue(session: session, reason: reason)
    }

    /// Retargets every queued entry currently waiting on `previousBlockingTurn`. Only
    /// `.queued` entries participate: a claimed entry's blocker describes a dispatch already
    /// under way, which each caller resolves on its own terms.
    private func retargetQueuedCodexFallbackBlockers(
        from previousBlockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        to blockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        session: AgentTabSession
    ) {
        for index in session.codexFallbackQueue.indices {
            guard session.codexFallbackQueue[index].state == .queued,
                  session.codexFallbackQueue[index].blockingTurn == previousBlockingTurn
            else { continue }
            session.codexFallbackQueue[index].blockingTurn = blockingTurn
        }
    }

    /// Releases entries whose blocking turn is proven finished. An in-flight dispatch is
    /// deliberately left alone: it is already past the claim and owns its own completion.
    private func clearCodexFallbackBlockers(
        matching blockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        session: AgentTabSession
    ) {
        guard blockingTurn != nil else { return }
        retargetQueuedCodexFallbackBlockers(
            from: blockingTurn,
            to: nil,
            session: session
        )
    }

    /// Moves the queue onto a different blocking turn, in-flight dispatch included: a rebind
    /// means the turn everything was waiting on has been superseded rather than finished, and
    /// the in-flight entry is the one whose lifecycle carries the queue forward.
    private func rebindCodexFallbackBlockers(
        from previousBlockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        to blockingTurn: AgentTabSession.CodexFallbackBlockingTurn,
        session: AgentTabSession
    ) {
        if var inFlight = session.codexFallbackDispatchInFlight,
           inFlight.blockingTurn == previousBlockingTurn
        {
            inFlight.blockingTurn = blockingTurn
            session.codexFallbackDispatchInFlight = inFlight
        }
        retargetQueuedCodexFallbackBlockers(
            from: previousBlockingTurn,
            to: blockingTurn,
            session: session
        )
    }

    /// The gate ownership and run lineage a first-turn dispatch held when it issued
    /// `turn/start`. Captured before the call because the call can outlive all of it:
    /// cancellation or controller replacement can hand the session to a different
    /// controller, run attempt, and gate owner while the request is still in flight.
    private struct CodexHookGateOwnerDispatchScope {
        let ownerToken: UUID
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let threadID: String
        let runID: UUID?
        let runAttemptID: UUID
    }

    private func codexHookGateOwnerDispatchScope(
        ownerToken: UUID?,
        controller: any CodexSessionControlling,
        session: AgentTabSession
    ) -> CodexHookGateOwnerDispatchScope? {
        guard let ownerToken,
              let threadID = session.codexConversationID,
              let runAttemptID = session.activeRunAttemptID
        else { return nil }
        return .init(
            ownerToken: ownerToken,
            controllerInstanceID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration,
            threadID: threadID,
            runID: session.runID,
            runAttemptID: runAttemptID
        )
    }

    /// Issues a hook-gate owner's first `turn/start` and binds the coalesced queue to the
    /// turn it accepts. The scope is captured before the call rather than after, because the
    /// call can outlive the gate ownership and run lineage it was issued under.
    @discardableResult
    private func startCodexHookGateOwnerTurn(
        ownerToken: UUID?,
        controller: any CodexSessionControlling,
        session: AgentTabSession,
        start: () async throws -> CodexTurnStartReceipt
    ) async throws -> CodexTurnStartReceipt {
        let scope = codexHookGateOwnerDispatchScope(
            ownerToken: ownerToken,
            controller: controller,
            session: session
        )
        let receipt = try await start()
        bindQueuedCodexFallbacksToAcceptedHookGateTurn(
            scope: scope,
            submissionID: receipt.provisionalSubmissionID,
            session: session
        )
        return receipt
    }

    /// Binds queued follow-ups to the turn a hook-gate owner has just had accepted.
    ///
    /// Releasing the gate resumes every coalesced waiter at once, and a resumed waiter's
    /// claim path validates run lineage only, so without a blocker it would start a second
    /// turn while this one is still running. The accepted `turn/start` receipt is the only
    /// identifier for the new turn available synchronously here — the authoritative identity
    /// arrives later on an independent event stream — so binding cannot wait for it.
    ///
    /// Every field of the blocker comes from the captured scope, and the scope must still be
    /// the session's current gate owner and lineage: a return that lost either would otherwise
    /// stamp a superseded turn's submission ID onto whatever controller and run now hold the
    /// session, and the gate would reject that same token moments later.
    private func bindQueuedCodexFallbacksToAcceptedHookGateTurn(
        scope: CodexHookGateOwnerDispatchScope?,
        submissionID: String,
        session: AgentTabSession
    ) {
        guard let scope,
              session.codexHookGateDispatchOwnerToken == scope.ownerToken,
              let controller = session.codexController,
              ObjectIdentifier(controller) == scope.controllerInstanceID,
              session.codexControllerGeneration == scope.controllerGeneration,
              session.codexConversationID == scope.threadID,
              session.runID == scope.runID,
              session.activeRunAttemptID == scope.runAttemptID,
              session.codexFallbackDispatchInFlight == nil,
              session.codexFallbackHookGateOwnerBlocker == nil,
              session.codexFallbackQueue.contains(where: {
                  $0.state == .queued && $0.blockingTurn == nil
              })
        else { return }
        let blockingTurn = AgentTabSession.CodexFallbackBlockingTurn(
            threadID: scope.threadID,
            turnID: submissionID,
            controllerInstanceID: scope.controllerInstanceID,
            controllerGeneration: scope.controllerGeneration,
            runID: scope.runID,
            runAttemptID: scope.runAttemptID
        )
        session.codexFallbackHookGateOwnerBlocker = blockingTurn
        rebindCodexFallbackBlockers(from: nil, to: blockingTurn, session: session)
    }

    /// Binds queued follow-ups that wait behind no turn yet to the turn that announces its
    /// lifecycle start. The accepted receipt and the event stream are independent, so either can
    /// arrive first. When the start comes first, waiting for the receipt would risk this turn
    /// ending first. When the receipt came first, a follow-up queued since then has no other
    /// chance to be bound. Without a blocker, the completion would release neither.
    private func bindUnboundCodexFallbacksToStartedTurn(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        guard session.codexFallbackHookGateOwnerBlocker == nil,
              session.codexFallbackDispatchInFlight == nil,
              identity.threadID == session.codexConversationID,
              identity.runID == session.runID,
              identity.runAttemptID == session.activeRunAttemptID,
              session.codexFallbackQueue.contains(where: {
                  $0.state == .queued && $0.blockingTurn == nil
              })
        else { return }
        let blockingTurn = codexFallbackBlockingTurn(for: identity)
        session.codexFallbackHookGateOwnerBlocker = blockingTurn
        rebindCodexFallbackBlockers(from: nil, to: blockingTurn, session: session)
    }

    /// Gives up what is still queued when a run ends, unless a queued follow-up was already claimed to
    /// run next. A queued follow-up is released only by the identified completion of the turn it waits
    /// for, and that can't come anymore, whichever turn that is. Returns whether a message that an agent
    /// was told is queued was among them.
    private func abandonCodexFallbackQueueAtRunEnd(session: AgentTabSession) -> Bool {
        let ownerBlocker = session.codexFallbackHookGateOwnerBlocker
        session.codexFallbackHookGateOwnerBlocker = nil
        let hasClaimedSuccessor = session.codexFallbackQueue.contains {
            if case .eligibleForSuccessor = $0.state {
                true
            } else {
                false
            }
        }
        let head = session.codexFallbackDispatchInFlight
        if hasClaimedSuccessor, head?.state == .lifecycleStarted {
            // The identified turn completed. Its late receipt no longer owns the successor's slot.
            session.codexFallbackDispatchInFlight = nil
        }
        let dispatchFollowsOwner = ownerBlocker != nil
            && session.codexFallbackDispatchInFlight?.blockingTurn == ownerBlocker
        guard !hasClaimedSuccessor, !session.codexFallbackQueue.isEmpty || dispatchFollowsOwner || head?.delivery.state == .queued else { return false }
        let hasSteer = session.codexFallbackQueue.contains(where: \.origin.isMCP)
            || (head?.delivery.state == .queued && head?.origin.isMCP == true)
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-ups were cancelled because the run they waited for ended."
        )
        return hasSteer
    }

    /// Promotes a receipt-derived blocker to the authoritative blocker for the same turn.
    /// Successor release matches blockers by exact equality, so an entry left holding the
    /// receipt-derived value would never be handed to the turn it is waiting on.
    private func upgradeCodexFallbackHookGateOwnerBlocker(
        to identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        guard let pending = session.codexFallbackHookGateOwnerBlocker,
              identity.threadID == pending.threadID,
              identity.controllerInstanceID == pending.controllerInstanceID,
              identity.controllerGeneration == pending.controllerGeneration,
              identity.runID == pending.runID,
              identity.runAttemptID == pending.runAttemptID
        else { return }
        session.codexFallbackHookGateOwnerBlocker = nil
        let blockingTurn = codexFallbackBlockingTurn(for: identity)
        guard blockingTurn != pending else { return }
        rebindCodexFallbackBlockers(from: pending, to: blockingTurn, session: session)
    }

    private func bindCodexFallbackQueueToStartedTurn(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        upgradeCodexFallbackHookGateOwnerBlocker(to: identity, session: session)
        bindUnboundCodexFallbacksToStartedTurn(identity, session: session)
        guard let inFlight = session.codexFallbackDispatchInFlight else { return }
        // Successor dispatches begin a new run attempt, so lineage deliberately
        // excludes runAttemptID.
        guard identity.threadID == inFlight.originThreadID,
              identity.controllerInstanceID == inFlight.originControllerInstanceID,
              identity.controllerGeneration == inFlight.originControllerGeneration,
              identity.runID == inFlight.originRunID,
              markCodexFallbackDispatchStarted(inFlight, session: session) else { return }
        rebindCodexFallbackBlockers(
            from: inFlight.blockingTurn,
            to: codexFallbackBlockingTurn(for: identity),
            session: session
        )
    }

    /// Records that the turn of the follow-up being sent has started, and returns whether that was
    /// new. The entry is kept only until its request returns.
    private func markCodexFallbackDispatchStarted(
        _ dispatch: AgentTabSession.CodexFallbackQueueEntry,
        session: AgentTabSession
    ) -> Bool {
        switch dispatch.state {
        case .awaitingLifecycleStart:
            session.codexFallbackDispatchInFlight = nil
        case .dispatching:
            session.codexFallbackDispatchInFlight?.state = .lifecycleStarted
        case .lifecycleStarted, .queued, .eligibleForSuccessor:
            return false
        }
        return true
    }

    private func codexFallbackSuccessorForCompletion(
        turnID: String?,
        status: CodexNativeSessionController.TurnStatus,
        completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?,
        session: AgentTabSession
    ) async -> AgentRunTerminalCommitBarrier.ProviderSuccessor? {
        guard status == .completed,
              let turnID,
              let completedIdentity,
              completedIdentity.turnID == turnID,
              let queuedHead = session.codexFallbackQueue.first,
              queuedHead.state == .queued,
              queuedHead.blockingTurn == codexFallbackBlockingTurn(for: completedIdentity),
              let controller = session.codexController,
              ObjectIdentifier(controller) == queuedHead.originControllerInstanceID
        else { return nil }
        let hookGateDispatchOwnerToken: UUID?
        do {
            hookGateDispatchOwnerToken = try await gateFirstTurnForCodexHooks(
                session: session,
                controller: controller
            )
        } catch {
            return nil
        }
        var claimedSuccessor = false
        defer {
            if let hookGateDispatchOwnerToken {
                session.finishCodexHookGateOwnerDispatch(
                    token: hookGateDispatchOwnerToken,
                    succeeded: claimedSuccessor
                )
            }
        }
        guard var head = session.codexFallbackQueue.first,
              head.id == queuedHead.id,
              head.state == .queued,
              head.blockingTurn == codexFallbackBlockingTurn(for: completedIdentity)
        else { return nil }
        head.state = .eligibleForSuccessor(completedTurnID: turnID)
        session.codexFallbackQueue[0] = head
        claimedSuccessor = true
        return .init(
            id: head.id,
            transitionKind: .relatedFollowUp,
            consumeAfterPublication: { [weak self, weak session] revision, publicationResult in
                guard let self, let session,
                      revision.providerSuccessorID == head.id, head.delivery.matches(session),
                      session.codexFallbackQueue.first?.id == head.id,
                      session.codexFallbackQueue.first?.state == head.state
                else { return false }
                switch publicationResult {
                case .accepted:
                    break
                case let .rejected(reason):
                    guard Self.codexFallbackPublicationRejectionIsRetryable(reason) else {
                        abandonCodexFallbackQueue(
                            session: session,
                            reason: "Codex queued follow-up was cancelled because terminal publication was permanently rejected (\(reason))."
                        )
                        return false
                    }
                    viewModel?.publishMCPStateChange(for: session)
                    return false
                case .stale:
                    abandonCodexFallbackQueue(
                        session: session,
                        reason: "Codex queued follow-up was cancelled because terminal publication became stale."
                    )
                    viewModel?.publishMCPStateChange(for: session)
                    return false
                }
                guard let claimedHead = claimCodexFallbackHead(
                    session: session,
                    expectedQueueID: head.id,
                    beginsSuccessorAttempt: true
                ) else {
                    viewModel?.publishMCPStateChange(for: session)
                    return false
                }
                Task { @MainActor [weak self, weak session, ownership = session.activeRunOwnership] in
                    guard let self, let session else { return }
                    await dispatchClaimedCodexFallback(claimedHead, session: session, ownership: ownership)
                }
                return true
            }
        )
    }

    private static func codexFallbackPublicationRejectionIsRetryable(_ reason: String) -> Bool {
        switch reason {
        case "activation_replaced",
             "different_commit_already_published",
             "missing_successor_epoch",
             "missing_terminal_publication_envelope",
             "session_or_activation_mismatch",
             "stale_activation",
             "unknown_epoch",
             "view_model_deallocated":
            false
        default:
            true
        }
    }

    private func scheduleCodexFallbackSuccessorRetryIfNeeded(
        session: AgentTabSession,
        request: AgentRunTerminalCommitBarrier.Request,
        providerSuccessor: AgentRunTerminalCommitBarrier.ProviderSuccessor
    ) {
        guard session.codexFallbackSuccessorRetryTask == nil,
              let head = session.codexFallbackQueue.first,
              head.id == providerSuccessor.id,
              case .eligibleForSuccessor = head.state
        else { return }
        session.codexFallbackSuccessorRetryTask = Task { @MainActor [weak self, weak session] in
            // Whoever cancels this task clears the slot, and another task can be in it by now.
            defer {
                if !Task.isCancelled {
                    session?.codexFallbackSuccessorRetryTask = nil
                }
            }
            var retryDelayNanos: UInt64 = 10_000_000
            while !Task.isCancelled {
                guard let self, let session,
                      let head = session.codexFallbackQueue.first,
                      head.id == providerSuccessor.id,
                      case .eligibleForSuccessor = head.state,
                      let terminalCommitBarrier
                else { return }
                _ = await terminalCommitBarrier.commit(request)
                guard session.codexFallbackQueue.first?.id == providerSuccessor.id,
                      session.codexFallbackQueue.first?.state == head.state
                else { return }
                try? await Task.sleep(nanoseconds: retryDelayNanos)
                retryDelayNanos = min(retryDelayNanos * 2, 1_000_000_000)
            }
        }
    }

    private func abandonCodexFallbackQueueBlockedByTerminalTurn(
        _ completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?,
        status: CodexNativeSessionController.TurnStatus,
        session: AgentTabSession
    ) {
        guard status != .completed,
              let completedIdentity
        else { return }
        let blocker = codexFallbackBlockingTurn(for: completedIdentity)
        let queuedDependsOnCompletedTurn = session.codexFallbackQueue.contains {
            $0.blockingTurn == blocker
        }
        let inFlightDependsOnCompletedTurn = session.codexFallbackDispatchInFlight?.blockingTurn == blocker
        guard queuedDependsOnCompletedTurn || inFlightDependsOnCompletedTurn else { return }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-ups were cancelled because the turn they followed ended with \(status)."
        )
    }

    private static func normalizedCodexSelectionModelRaw(from raw: String?) -> String {
        let specifier = CodexModelSpecifier(raw: raw)
        guard let baseModel = specifier.baseModel else { return AgentModel.defaultModel.rawValue }
        if let serviceTier = CodexServiceTierVariantCatalog.supportedServiceTier(
            baseModelID: baseModel,
            serviceTier: specifier.serviceTier
        ) {
            return "\(baseModel)-\(serviceTier)"
        }
        return baseModel
    }

    private func shouldShowNativeSlashCommand(
        _ command: NativeSlashCommand,
        session: AgentTabSession
    ) -> Bool {
        switch command {
        case .compact:
            !session.runState.isActive && hasKnownCodexThread(session)
        case .goal:
            CodexGoalSupport.isEnabled
        case .computerUse:
            CodexComputerUseWorkflow.isEnabled
        }
    }

    /// The chat's saved thread ID or rollout path tells us whether it has a thread, even when the
    /// tab has no running Codex process.
    private func hasKnownCodexThread(_ session: AgentTabSession) -> Bool {
        if let conversationID = session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !conversationID.isEmpty
        {
            return true
        }
        if let rolloutPath = session.codexRolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rolloutPath.isEmpty
        {
            return true
        }
        return false
    }

    private func isHeadlessAgent(_: AgentProviderKind) -> Bool {
        false
    }

    private func stopCodexToolTracking(
        for session: AgentTabSession
    ) {
        let runID = session.runID
        guard let controller = toolTrackingByTabID.removeValue(forKey: session.tabID) else {
            guard let runID else { return }
            Task { await ServerNetworkManager.shared.unregisterToolObservers(for: runID) }
            return
        }
        Task {
            await controller.stopTracking()
            if let runID {
                await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
            }
        }
    }

    private func stopCodexToolTrackingAndWait(
        for session: AgentTabSession
    ) async {
        let runID = session.runID
        guard let controller = toolTrackingByTabID.removeValue(forKey: session.tabID) else {
            if let runID {
                await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
            }
            return
        }
        await controller.stopTracking()
        if let runID {
            await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
        }
    }

    private func stopCodexToolTrackingAndWait(
        for session: AgentTabSession,
        matchingRunID runID: UUID?
    ) async {
        guard let runID else { return }
        guard let controller = toolTrackingByTabID[session.tabID], controller.trackedRunID == runID else {
            await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
            return
        }
        toolTrackingByTabID.removeValue(forKey: session.tabID)
        await controller.stopTracking()
        await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
    }

    func handleProviderSwitch(
        from oldAgent: AgentProviderKind,
        to newAgent: AgentProviderKind,
        session: AgentTabSession
    ) {
        if isHeadlessAgent(oldAgent) || isHeadlessAgent(newAgent) {
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
        }
        if oldAgent == .codexExec, newAgent != .codexExec {
            cancelCodexThreadNameSync(for: session.tabID)
            cancelCodexTabScopedControllerTasks(for: session.tabID)
            if let controller = session.codexController {
                retireCodexController(
                    controller,
                    tabID: session.tabID,
                    source: "provider-switch"
                )
            }
            clearCodexControllerInstanceState(for: session)
            session.pendingCodexComputerUseActivation = nil
            session.codexEventTask?.cancel()
            session.codexEventTask = nil
            session.codexEventTaskRunID = nil
            session.codexLastEventAt = nil
            stopCodexToolTracking(for: session)
            resetCodexWatchdogState(session)
            resetCodexResumeTimeoutState(for: session)
            session.codexConversationID = nil
            session.codexRolloutPath = nil
            session.providerCleanupHandle = nil
            session.codexContextUsage = nil
            viewModel?.clearContextUsageSnapshot(for: session)
            session.codexModel = nil
            session.codexReasoningEffort = nil
            session.codexNeedsReconnect = false
            session.codexNativeStartupDisposition = nil
        }
    }

    func handleToolPreferencesChanged(for session: AgentTabSession) {
        guard session.selectedAgent == .codexExec else { return }
        cancelCodexIdleShutdown(for: session.tabID)
        session.codexToolPreferencesGeneration += 1
        session.codexNeedsReconnect = true
        guard !session.runState.isActive else {
            updateCodexStallWatchdogState(for: session)
            return
        }
        // Keep the controller warm, but reconnect on the next send so thread-level
        // config overrides are rebuilt from current preferences. Active turns keep
        // their existing settings until the next turn starts.
        stopCodexToolTracking(for: session)
    }

    /// An error of the fresh attempt that follows a missing rollout. That attempt asked Codex for a
    /// new thread, so its failure isn't a failed resume. The description is the original error's, so
    /// checks that read the text, such as the sign-in check, still see it.
    private struct CodexFreshStartFallbackFailure: LocalizedError {
        let underlyingError: Error

        var errorDescription: String? {
            underlyingError.localizedDescription
        }
    }

    /// Starts or resumes the thread on `controller`. A resume that failed because Codex cannot find
    /// its rollout retries as a fresh thread when the caller allows it and `canRetryWithoutResume`
    /// holds for that failure once it arrives; otherwise the resume's own error is thrown. An error of
    /// that fresh attempt is thrown as `CodexFreshStartFallbackFailure`, except a cancellation.
    private func startCodexNativeSession(
        controller: any CodexSessionControlling,
        existingRef: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        allowMissingRolloutFallback: Bool,
        canRetryWithoutResume: (Error) -> Bool
    ) async throws -> CodexNativeSessionStartResult {
        do {
            let ref = try await controller.startOrResume(
                existing: existingRef,
                baseInstructions: baseInstructions,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier
            )
            return CodexNativeSessionStartResult(
                sessionRef: ref,
                fallbackReason: nil,
                disposition: existingRef == nil ? .fresh : .resumed
            )
        } catch {
            guard allowMissingRolloutFallback,
                  Self.shouldRetryCodexStartWithoutResume(existingRef: existingRef, error: error),
                  canRetryWithoutResume(error)
            else {
                throw error
            }
            logCodex("[AgentModeVM][CodexReconnect] resume failed due to missing rollout path; retrying with a fresh thread start")
            do {
                let ref = try await controller.startOrResume(
                    existing: nil,
                    baseInstructions: baseInstructions,
                    model: model,
                    reasoningEffort: reasoningEffort,
                    serviceTier: serviceTier
                )
                return CodexNativeSessionStartResult(
                    sessionRef: ref,
                    fallbackReason: .missingRollout,
                    disposition: .resumeFellBackToFresh
                )
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                throw CodexFreshStartFallbackFailure(underlyingError: error)
            }
        }
    }

    private static func shouldRetryCodexStartWithoutResume(
        existingRef: CodexNativeSessionController.SessionRef?,
        error: Error
    ) -> Bool {
        guard existingRef != nil, !Task.isCancelled else { return false }
        if error is CancellationError {
            return false
        }
        if case let CodexAppServerClient.ClientError.requestFailed(failure) = error {
            // Only these requests can report that the saved thread is gone. The same text from any
            // other request, such as one sent after the thread resumed, doesn't mean that.
            guard ["thread/resume", "thread/memoryMode/set"].contains(failure.method) else { return false }
            if CodexAppServerClient.isMissingRolloutPathResolutionMessage(failure.message) {
                // A typed rollout-path diagnostic is decided here: once its code or path rules it
                // out, the looser text classification below must not accept it.
                return failure.code != -32601 && failure.code != -32602
                    && CodexAppServerClient.isMissingRolloutPathResolutionMessage(
                        failure.message,
                        expectedRolloutPath: existingRef?.rolloutPath
                    )
            }
        }

        let nsError = error as NSError
        let candidates = [
            error.localizedDescription,
            nsError.localizedFailureReason,
            nsError.localizedRecoverySuggestion
        ].compactMap(\.self)

        return candidates.contains {
            isMissingRolloutErrorMessage($0, expectedRolloutPath: existingRef?.rolloutPath)
        }
    }

    /// Codex has the messages that are still in the chat, also when it never answered them.
    private static func hasResumeEligibleCodexHistory(_ items: [AgentChatItem], besides messageID: UUID?) -> Bool {
        items.contains { $0.id != messageID && !$0.isUnsentMessageNote }
    }

    private static func normalizedCodexResumeTimeoutTarget(
        conversationID: String?,
        rolloutPath: String?
    ) -> AgentModeViewModel.CodexResumeTimeoutState? {
        let normalizedConversationID = conversationID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedConversationID = normalizedConversationID?.isEmpty == false ? normalizedConversationID : nil
        guard resolvedConversationID != nil || rolloutPath != nil else {
            return nil
        }
        return AgentModeViewModel.CodexResumeTimeoutState(
            conversationID: resolvedConversationID,
            rolloutPath: rolloutPath,
            consecutiveTimeouts: 0
        )
    }

    private static func isCodexResumeAttempt(_ existingRef: CodexNativeSessionController.SessionRef?) -> Bool {
        guard let existingRef else { return false }
        return normalizedCodexResumeTimeoutTarget(
            conversationID: existingRef.conversationID,
            rolloutPath: existingRef.rolloutPath
        ) != nil
    }

    /// The reconnect flag asks for a rebuilt runtime, not for a resume. With no saved thread
    /// identity the start is fresh whatever set the flag; a saved thread is resumed when a
    /// reconnect was requested or no controller holds a live thread. A saved rollout path or a
    /// blank ID still becomes a resume target, so the controller rejects it instead of a fresh
    /// thread silently replacing that history.
    private static func codexResumeCandidate(
        for session: AgentTabSession,
        skipResumeWhenNoPriorCodexHistory: Bool
    ) -> CodexNativeSessionController.SessionRef? {
        guard session.codexConversationID != nil || session.codexRolloutPath != nil,
              session.codexNeedsReconnect || session.codexController?.hasActiveThread != true,
              !skipResumeWhenNoPriorCodexHistory
        else {
            return nil
        }
        return CodexNativeSessionController.SessionRef(
            conversationID: session.codexConversationID ?? "",
            rolloutPath: session.codexRolloutPath,
            model: session.codexModel,
            reasoningEffort: session.codexReasoningEffort
        )
    }

    private func resetCodexResumeTimeoutState(for session: AgentTabSession) {
        session.codexResumeTimeoutState = .init()
    }

    @discardableResult
    private func recordCodexResumeTimeout(
        for session: AgentTabSession,
        existingRef: CodexNativeSessionController.SessionRef
    ) -> Int {
        guard let target = Self.normalizedCodexResumeTimeoutTarget(
            conversationID: existingRef.conversationID,
            rolloutPath: existingRef.rolloutPath
        ) else {
            resetCodexResumeTimeoutState(for: session)
            return 0
        }

        if session.codexResumeTimeoutState.conversationID == target.conversationID,
           session.codexResumeTimeoutState.rolloutPath == target.rolloutPath
        {
            session.codexResumeTimeoutState.consecutiveTimeouts += 1
        } else {
            session.codexResumeTimeoutState = AgentModeViewModel.CodexResumeTimeoutState(
                conversationID: target.conversationID,
                rolloutPath: target.rolloutPath,
                consecutiveTimeouts: 1
            )
        }

        let count = session.codexResumeTimeoutState.consecutiveTimeouts
        logCodex("[AgentModeVM][CodexReconnect] recorded resume timeout for tab \(session.tabID) targetConversation=\(target.conversationID ?? "nil") targetRollout=\(target.rolloutPath ?? "nil") count=\(count)")
        return count
    }

    @discardableResult
    private func recordCodexResumeTimeoutIfNeeded(
        session: AgentTabSession,
        existingRef: CodexNativeSessionController.SessionRef,
        error: Error
    ) -> Int? {
        guard CodexAppServerClient.isTimeoutError(error) else {
            return nil
        }
        return recordCodexResumeTimeout(for: session, existingRef: existingRef)
    }

    private func makeCodexRunLease(
        tabID: UUID,
        runID: UUID,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false
    ) -> MCPBootstrapLease? {
        guard shouldManageCodexTooling else { return nil }
        viewModel?.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
        let leaseSpec = MCPBootstrapLeaseSpec.agentMode(
            tabID: tabID,
            runID: runID,
            gateID: UUID(),
            windowID: windowID,
            agent: .codexExec,
            taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools
        )
        return MCPBootstrapLease(
            spec: leaseSpec,
            readinessRequirement: { [weak viewModel] in
                guard let viewModel else { throw MCPBootstrapReadinessError.readinessHostUnavailable }
                try await viewModel.requireMCPServerEnabledForThreadStart()
            },
            policyInstaller: MCPBootstrapLease.agentModePolicyInstaller(connectionPolicyInstaller)
        )
    }

    private static func resumeRecoveryMessage() -> String {
        "Codex couldn't resume the previous thread because its rollout file was missing. Started a fresh thread."
    }

    private static func recoveryMessage(for fallbackReason: CodexNativeSessionFallbackReason) -> String {
        switch fallbackReason {
        case .missingRollout:
            resumeRecoveryMessage()
        }
    }

    private static func missedCodexCompletionRecoveryMessage() -> String {
        "Repo Prompt reconnected after a quiet period and confirmed that Codex completed the turn."
    }

    private static func unresolvedCodexIdleRecoveryMessage() -> String {
        "Codex became idle before the run resolved. Send a message to continue."
    }

    private static func failedCodexIdleRecoveryMessage() -> String {
        "Codex's last turn failed while Repo Prompt was reconnecting."
    }

    private static func isMissingRolloutErrorMessage(
        _ message: String,
        expectedRolloutPath: String?
    ) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let noRolloutFoundPrefix = "no rollout found for thread id "
        if normalized.hasPrefix(noRolloutFoundPrefix) {
            let threadID = normalized.dropFirst(noRolloutFoundPrefix.count)
            if !threadID.isEmpty, !threadID.contains(where: \.isWhitespace) {
                return true
            }
        }

        if CodexAppServerClient.isMissingRolloutPathResolutionMessage(
            message,
            expectedRolloutPath: expectedRolloutPath
        ) {
            return true
        }
        guard normalized.contains("rollout") else { return false }
        let hasLoadFailure = normalized.contains("failed to load rollout")
            || normalized.contains("failed loading rollout")
            || normalized.contains("failed to open rollout")
        let hasMissingFileSignal = normalized.contains("no such file")
            || normalized.contains("os error 2")
            || normalized.contains("enoent")
        return hasLoadFailure && hasMissingFileSignal
    }

    private static func isRetriableStreamErrorMessage(_ message: String) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized.hasPrefix("reconnecting")
            || normalized.contains("reconnecting...")
            || normalized.contains("will retry")
            || normalized.contains("retrying")
    }

    /// Identity comparison is safe because CodexSessionControlling is class-constrained.
    private static func sameCodexControllerInstance(
        _ lhs: any CodexSessionControlling,
        _ rhs: any CodexSessionControlling
    ) -> Bool {
        ObjectIdentifier(lhs as AnyObject) == ObjectIdentifier(rhs as AnyObject)
    }

    private func clearCodexRecoveryAttempt(
        for runID: UUID?,
        runAttemptID: UUID? = nil
    ) {
        guard let runID else { return }
        if let runAttemptID {
            let key = CodexRecoveryAttemptKey(runID: runID, runAttemptID: runAttemptID)
            codexRecoveryAttemptKeys.remove(key)
            codexActiveReattachAttemptKeys.remove(key)
        } else {
            codexRecoveryAttemptKeys = Set(
                codexRecoveryAttemptKeys.filter { $0.runID != runID }
            )
            codexActiveReattachAttemptKeys = Set(
                codexActiveReattachAttemptKeys.filter { $0.runID != runID }
            )
        }
        codexReattachReconciliationsByTabID = codexReattachReconciliationsByTabID.filter { _, reconciliation in
            guard reconciliation.runID == runID else { return true }
            if let runAttemptID {
                return reconciliation.runAttemptID != runAttemptID
            }
            return false
        }
    }

    func scheduleCodexThreadNameSyncIfPossible(
        for session: AgentTabSession,
        name rawName: String?,
        explicitThreadID rawThreadID: String?,
        source: String
    ) {
        guard session.selectedAgent == .codexExec,
              let controller = session.codexController
        else { return }
        let validatedName = AgentSession.validatedName(rawName ?? "")
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let trimmedThreadID = rawThreadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitThreadID = trimmedThreadID?.isEmpty == false ? trimmedThreadID : nil
        let tabID = session.tabID
        pendingCodexThreadNameSyncByTabID[tabID] = PendingCodexThreadNameSync(
            tabID: tabID,
            name: validatedName,
            explicitThreadID: explicitThreadID,
            source: source,
            controller: controller
        )
        guard codexThreadNameSyncTaskByTabID[tabID] == nil else { return }
        let generation = UUID()
        codexThreadNameSyncTaskByTabID[tabID] = (
            generation: generation,
            task: Task { [weak self, weak session] in
                guard let self else { return }
                await runCodexThreadNameSyncLoop(tabID: tabID, generation: generation, session: session)
            }
        )
    }

    private func runCodexThreadNameSyncLoop(
        tabID: UUID,
        generation: UUID,
        session weakSession: AgentTabSession?
    ) async {
        defer {
            if codexThreadNameSyncTaskByTabID[tabID]?.generation == generation {
                codexThreadNameSyncTaskByTabID.removeValue(forKey: tabID)
            }
        }
        while !Task.isCancelled {
            guard let pending = pendingCodexThreadNameSyncByTabID.removeValue(forKey: tabID) else { return }
            guard let session = weakSession,
                  session.selectedAgent == .codexExec,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, pending.controller)
            else {
                continue
            }
            let sessionThreadID = session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedThreadID = pending.explicitThreadID
                ?? (sessionThreadID?.isEmpty == false ? sessionThreadID : nil)
            do {
                try await pending.controller.setThreadName(pending.name, threadID: resolvedThreadID)
            } catch is CancellationError {
                return
            } catch {
                logCodex("[AgentModeVM][CodexThreadName] failed to sync thread name for tab \(pending.tabID) source=\(pending.source): \(error.localizedDescription)")
            }
        }
    }

    private func cancelCodexThreadNameSync(for tabID: UUID) {
        pendingCodexThreadNameSyncByTabID.removeValue(forKey: tabID)
        codexThreadNameSyncTaskByTabID.removeValue(forKey: tabID)?.task.cancel()
    }

    private func stopAllCodexThreadNameSyncTasks() {
        pendingCodexThreadNameSyncByTabID.removeAll()
        let tasks = codexThreadNameSyncTaskByTabID.values.map(\.task)
        codexThreadNameSyncTaskByTabID.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    /// Whether an `ensureCodexNativeSession` call for this session is still deciding whether its
    /// start is published. While one is, no other caller may use the tab's controller.
    private func hasCodexStartupClaim(for session: AgentTabSession) -> Bool {
        codexStartupClaimsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
    }

    /// Whether the session still has the run, attempt, controller instance, and generation that
    /// own a native start.
    private func codexStartupIdentityIsCurrent(
        for session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID?,
        controllerID: ObjectIdentifier,
        controllerGeneration: UUID
    ) -> Bool {
        session.runID == runID
            && session.activeRunAttemptID == runAttemptID
            && session.codexController.map(ObjectIdentifier.init) == controllerID
            && session.codexControllerGeneration == controllerGeneration
    }

    /// Records a successful start for the enclosing routing wait to publish, or returns false when
    /// the start no longer belongs to the run, attempt, and controller it began under.
    private func stageCodexNativeSessionStartResult(
        _ result: CodexNativeSessionStartResult,
        for session: AgentTabSession,
        preferenceGeneration: Int,
        runID: UUID,
        runAttemptID: UUID?,
        controller: any CodexSessionControlling,
        controllerGeneration: UUID
    ) -> Bool {
        guard result.sessionRef != nil,
              pendingCodexStartsByTabID[session.tabID]?.sessionID != ObjectIdentifier(session),
              !Task.isCancelled,
              codexStartupIdentityIsCurrent(
                  for: session,
                  runID: runID,
                  runAttemptID: runAttemptID,
                  controllerID: ObjectIdentifier(controller),
                  controllerGeneration: controllerGeneration
              )
        else { return false }
        pendingCodexStartsByTabID[session.tabID] = PendingCodexStart(
            result: result,
            preferenceGeneration: preferenceGeneration,
            sessionID: ObjectIdentifier(session),
            runID: runID,
            runAttemptID: runAttemptID,
            controllerID: ObjectIdentifier(controller),
            controllerGeneration: controllerGeneration
        )
        return true
    }

    /// Publishes the staged start once its route is confirmed, if the run, attempt, controller
    /// instance, and controller generation it was staged under are all still current.
    private func commitPendingCodexStart(for session: AgentTabSession, runID: UUID) -> Bool {
        guard let pending = pendingCodexStartsByTabID[session.tabID],
              !Task.isCancelled,
              pending.sessionID == ObjectIdentifier(session),
              pending.runID == runID,
              codexStartupIdentityIsCurrent(
                  for: session,
                  runID: runID,
                  runAttemptID: pending.runAttemptID,
                  controllerID: pending.controllerID,
                  controllerGeneration: pending.controllerGeneration
              )
        else { return false }
        pendingCodexStartsByTabID.removeValue(forKey: session.tabID)
        applyCodexNativeSessionStartResult(
            pending.result,
            to: session,
            preferenceGenerationAtStart: pending.preferenceGeneration
        )
        return true
    }

    /// Drops the session's staged start, or only the one staged on `controllerID` when given.
    private func discardPendingCodexStart(
        for session: AgentTabSession,
        controllerID: ObjectIdentifier? = nil
    ) {
        guard let pending = pendingCodexStartsByTabID[session.tabID],
              pending.sessionID == ObjectIdentifier(session),
              controllerID == nil || pending.controllerID == controllerID
        else { return }
        pendingCodexStartsByTabID.removeValue(forKey: session.tabID)
        logCodex("[AgentModeVM][CodexBootstrap] discarded uncommitted thread \(pending.result.sessionRef?.conversationID ?? "nil") for tab \(session.tabID)")
    }

    /// Retires the controller that produced a start that was never published, only while that
    /// exact instance and generation is still installed; a successor controller is left alone.
    /// The saved thread stays the next resume target, so no reconnect flag is left behind.
    private func retireUncommittedCodexControllerIfInstalled(
        for session: AgentTabSession,
        pending: PendingCodexStart,
        source: String
    ) {
        guard session.codexControllerGeneration == pending.controllerGeneration,
              let controller = session.codexController,
              ObjectIdentifier(controller) == pending.controllerID
        else { return }
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: controller,
            source: source,
            preserveRunID: true
        )
        session.codexNeedsReconnect = false
    }

    private func applyCodexNativeSessionStartResult(
        _ startResult: CodexNativeSessionStartResult,
        to session: AgentTabSession,
        preferenceGenerationAtStart: Int
    ) {
        session.codexNativeStartupDisposition = startResult.disposition
        if let fallbackReason = startResult.fallbackReason {
            let recoveryNoticeItem = AgentChatItem.system(
                Self.recoveryMessage(for: fallbackReason),
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(recoveryNoticeItem)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        }
        if let ref = startResult.sessionRef {
            session.codexConversationID = ref.conversationID
            session.codexRolloutPath = ref.rolloutPath
            session.providerCleanupHandle = ProviderConversationCleanupHandle(
                provider: AgentProviderKind.codexExec.rawValue,
                conversationID: ref.conversationID,
                rolloutPath: ref.rolloutPath
            )
            session.codexModel = ref.model
            session.codexReasoningEffort = ref.reasoningEffort
            // Thread-level config is captured by thread/start or thread/resume. turn/start
            // cannot carry config overrides, so a preference change while startOrResume is
            // suspended must remain pending for the next controller reconnect.
            if session.codexToolPreferencesGeneration == preferenceGenerationAtStart {
                session.codexNeedsReconnect = false
                logCodex("[AgentModeVM][CodexReconnect] reconnect flag cleared for tab \(session.tabID) generation=\(preferenceGenerationAtStart)")
            } else {
                session.codexNeedsReconnect = true
                logCodex("[AgentModeVM][CodexReconnect] reconnect preserved after generation mismatch (current=\(session.codexToolPreferencesGeneration) started=\(preferenceGenerationAtStart)); next ensure will rebuild thread config")
            }
            session.isDirty = true
            viewModel?.scheduleSave(for: session.tabID)
            scheduleCodexThreadNameSyncIfPossible(
                for: session,
                name: viewModel?.codexThreadDisplayName(for: session.tabID),
                explicitThreadID: ref.conversationID,
                source: "start-or-resume"
            )
        }
        resetCodexResumeTimeoutState(for: session)
    }

    private static let codexProcessEndedMessage =
        "Codex's process ended before it finished. The conversation is kept. Send a message to continue."

    private func recoveryFailureMessage(recoveryAlreadyAttempted: Bool = false) -> String {
        if recoveryAlreadyAttempted {
            return "Repo Prompt could not verify Codex's state after an automatic reconnect. Reconnect required."
        }
        return "Repo Prompt could not verify whether the Codex run is still active. Reconnect required."
    }

    private func beginCodexReattachReconciliation(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        expectedTurnID: String,
        expectedTurnKind: AgentTabSession.CodexTurnKind
    ) -> UUID {
        let token = UUID()
        codexReattachReconciliationsByTabID[session.tabID] = .init(
            token: token,
            runID: runID,
            runAttemptID: runAttemptID,
            expectedTurnID: expectedTurnID,
            expectedTurnKind: expectedTurnKind,
            bufferedCompletion: nil
        )
        return token
    }

    private func clearCodexReattachReconciliation(
        for tabID: UUID,
        token: UUID
    ) {
        guard codexReattachReconciliationsByTabID[tabID]?.token == token else { return }
        codexReattachReconciliationsByTabID.removeValue(forKey: tabID)
    }

    private func bufferCodexTurnCompletionDuringReattachIfNeeded(
        turnID: String?,
        status: CodexNativeSessionController.TurnStatus,
        failure: CodexNativeSessionController.TurnFailure?,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)?
    ) -> Bool {
        guard session.codexAuthoritativeActiveTurn == nil,
              session.codexAnonymousActiveTurn == nil,
              session.runState.isActive,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              let sourceController,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, sourceController),
              let normalizedTurnID = turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedTurnID.isEmpty,
              var reconciliation = codexReattachReconciliationsByTabID[session.tabID],
              reconciliation.runID == runID,
              reconciliation.runAttemptID == runAttemptID,
              reconciliation.expectedTurnID == normalizedTurnID
        else {
            return false
        }
        if reconciliation.bufferedCompletion == nil {
            reconciliation.bufferedCompletion = .init(
                turnID: normalizedTurnID,
                status: status,
                failure: failure
            )
            codexReattachReconciliationsByTabID[session.tabID] = reconciliation
            recordCodexWatchdogTransition(
                "activeReattachTerminalBuffered",
                session: session
            )
        }
        return true
    }

    private func replayBufferedCodexTurnCompletionIfNeeded(
        reconciliationToken: UUID?,
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async -> Bool {
        guard let reconciliationToken,
              let reconciliation = codexReattachReconciliationsByTabID[session.tabID],
              reconciliation.token == reconciliationToken,
              reconciliation.runID == session.runID,
              reconciliation.runAttemptID == session.activeRunAttemptID,
              session.runState.isActive,
              let activeController = session.codexController,
              Self.sameCodexControllerInstance(activeController, controller),
              let completion = reconciliation.bufferedCompletion
        else {
            return false
        }
        if session.codexAuthoritativeActiveTurn == nil {
            let priorPendingTurnKind = session.codexPendingTurnKind
            session.codexPendingTurnKind = reconciliation.expectedTurnKind
            guard installAuthoritativeCodexTurnForStart(
                turnID: reconciliation.expectedTurnID,
                session: session,
                sourceController: controller
            ) != nil else {
                session.codexPendingTurnKind = priorPendingTurnKind
                return false
            }
        }
        guard let identity = session.codexAuthoritativeActiveTurn,
              authoritativeCodexTurnIsCurrent(identity, session: session),
              identity.turnID == reconciliation.expectedTurnID
        else {
            return false
        }
        clearCodexReattachReconciliation(
            for: session.tabID,
            token: reconciliationToken
        )
        await handleCodexNativeEvent(
            .turnCompleted(
                turnID: completion.turnID,
                status: completion.status,
                failure: completion.failure
            ),
            session: session,
            sourceController: controller
        )
        return true
    }

    private func activeCodexReattachReconciliationIsComplete(
        for session: AgentTabSession
    ) -> Bool {
        guard let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID,
              codexActiveReattachAttemptKeys.contains(.init(
                  runID: runID,
                  runAttemptID: runAttemptID
              )),
              codexReattachReconciliationsByTabID[session.tabID] == nil,
              let identity = session.codexAuthoritativeActiveTurn
        else {
            return false
        }
        return authoritativeCodexTurnIsCurrent(identity, session: session)
    }

    /// Ends the run with the result of its own turn, `recoveryTurnID` on `threadID`. The thread's latest
    /// finished turn can be an earlier one, so the run fails when that turn has another ID or Codex never
    /// gave this one an ID. Only a compaction whose turn Codex never reported has nothing to compare.
    /// `droppedQueuedSteer` says whether the recovery already gave up a queued message that an agent sent.
    private func settleCodexIdleRecovery(
        session: AgentTabSession,
        snapshot: CodexNativeSessionController.ThreadSnapshot,
        threadID: String?,
        recoveryTurnID: String?,
        compactionTurnWasReported: Bool,
        droppedQueuedSteer: Bool
    ) async -> CodexRecoveryOutcome {
        if !session.isCodexCompactionInFlight || compactionTurnWasReported {
            guard let recoveryTurnID,
                  Self.nonBlankTurnID(snapshot.latestTerminalTurnID) == recoveryTurnID,
                  snapshot.latestTurnStatus != nil,
                  snapshot.conversationID == threadID
            else { return .unrecoverable(recoveryFailureMessage()) }
        }
        let settlement: (
            statusField: String,
            turnStatus: CodexNativeSessionController.TurnStatus,
            reason: String,
            notice: String?,
            errorMessage: String?,
            notifyOnCompleted: Bool,
            deleteDeferredFiles: Bool
        ) = switch snapshot.latestTurnStatus {
        case .some(.completed):
            (
                "completed",
                .completed,
                "stall-watchdog-missed-completion",
                Self.missedCodexCompletionRecoveryMessage(),
                nil,
                true,
                false
            )
        case .some(.failed):
            (
                "failed",
                .failed,
                "stall-watchdog-reconciled-failure",
                nil,
                Self.failedCodexIdleRecoveryMessage(),
                false,
                true
            )
        case .some(.interrupted):
            (
                "interrupted",
                .interrupted,
                "stall-watchdog-idle-interrupted",
                Self.unresolvedCodexIdleRecoveryMessage(),
                nil,
                false,
                false
            )
        case nil:
            (
                "unknown",
                .interrupted,
                "stall-watchdog-idle-unresolved",
                Self.unresolvedCodexIdleRecoveryMessage(),
                nil,
                false,
                false
            )
        }
        if let notice = settlement.notice {
            session.appendItem(AgentChatItem.system(
                notice,
                sequenceIndex: session.nextSequenceIndex
            ))
            viewModel?.scheduleSave(for: session.tabID)
        }
        if compactionTurnWasReported, settlement.turnStatus == .completed {
            markCodexContextCompacted(session)
        }
        await finalizeCodexRun(
            session,
            turnStatus: settlement.turnStatus,
            reason: settlement.reason,
            errorMessage: settlement.errorMessage,
            notifyOnCompleted: settlement.notifyOnCompleted,
            deleteDeferredFilesWhenFailureHasNoInFlight: settlement.deleteDeferredFiles,
            droppedQueuedSteer: droppedQueuedSteer
        )
        recordCodexWatchdogTransition(
            "idleSettlement",
            session: session,
            fields: ["status": settlement.statusField]
        )
        return .recovered
    }

    private func attemptCodexRecovery(
        session: AgentTabSession,
        expectedRunAttemptID: UUID
    ) async -> CodexRecoveryOutcome {
        // A startup that holds the claim owns the tab's controller until it publishes or fails.
        guard session.selectedAgent == .codexExec,
              session.runState.isActive,
              session.activeRunAttemptID == expectedRunAttemptID,
              !hasCodexStartupClaim(for: session),
              !hasPendingCodexInteraction(for: session)
        else {
            return .skipped
        }
        let expectedRunID = session.runID
        let recoveryTurnKind: AgentTabSession.CodexTurnKind = session.codexAuthoritativeActiveTurn?.turnKind
            ?? session.codexAnonymousActiveTurn?.turnKind
            ?? session.codexPendingTurnKind
            ?? .unknown
        // Read before a reconnect, which clears the tracked turn.
        let recoveryTurnID = currentNamedCodexTurnID(session)
        let recoveryThreadID = session.codexConversationID
        let isCompaction = session.isCodexCompactionInFlight
        let compactionTurnWasReported = isCompaction && hasCurrentCodexTurn(session)
        let stallRecoveryReason: CodexStallRecoveryReason
        let referenceDate = codexWatchdogReferenceDate(for: session)
        let expectedProgressGeneration = session.codexWatchdogState.progressGeneration
        let hardToolReasonsBeforeProbe = hardLocalToolLivenessReasons(for: session)
        if !hardToolReasonsBeforeProbe.isEmpty {
            recordCodexWatchdogProgress(for: session)
            recordCodexWatchdogTransition(
                "toolExempt",
                session: session,
                fields: ["reasonCount": String(hardToolReasonsBeforeProbe.count)]
            )
            logCodex("[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(session.tabID) while strong local tool liveness remains active reasons=\(hardToolReasonsBeforeProbe.joined(separator: ","))")
            return .skipped
        }
        guard let probeController = session.codexController else {
            return .unrecoverable(recoveryFailureMessage())
        }
        do {
            let snapshot: CodexNativeSessionController.ThreadSnapshot = if hasSoftLocalToolLiveness(for: session),
                                                                           let toolTurnID = currentAuthoritativeNativeToolTurnID(for: session)
            {
                try await probeController.readNativeToolProbeSnapshot(
                    expectedTurnID: toolTurnID,
                    timeout: codexRecoveryProbeTimeout
                )
            } else {
                try await probeController.readWatchdogProbeSnapshot(timeout: codexRecoveryProbeTimeout)
            }
            guard codexWatchdogAttemptRemainsCurrent(
                session: session,
                controller: probeController,
                expectedRunID: expectedRunID,
                expectedRunAttemptID: expectedRunAttemptID,
                expectedProgressGeneration: expectedProgressGeneration,
                checkpoint: "after-snapshot"
            ) else {
                return .skipped
            }
            let reportsPendingInteraction = snapshot.activeFlags.contains(where: Self.isCodexWaitingOnUserInputFlag)
                || snapshot.activeFlags.contains(where: Self.isCodexWaitingOnApprovalFlag)
            if reportsPendingInteraction {
                recordCodexWatchdogProgress(for: session)
                reconcileCodexReportedWaitingFlags(snapshot.activeFlags, session: session)
                recordCodexWatchdogTransition(
                    "interactionExempt",
                    session: session,
                    fields: ["activeFlagCount": String(snapshot.activeFlags.count)]
                )
                return .skipped
            }

            let blockingNativeToolNames = await probeController.outstandingBlockingNativeToolCallNames()
            guard codexWatchdogAttemptRemainsCurrent(
                session: session,
                controller: probeController,
                expectedRunID: expectedRunID,
                expectedRunAttemptID: expectedRunAttemptID,
                expectedProgressGeneration: expectedProgressGeneration,
                checkpoint: "after-blocking-native-tool-probe"
            ) else {
                return .skipped
            }
            if !blockingNativeToolNames.isEmpty {
                recordCodexWatchdogProgress(for: session)
                recordCodexWatchdogTransition(
                    "toolExempt",
                    session: session,
                    fields: [
                        "reasonCount": String(blockingNativeToolNames.count),
                        "source": "persisted-native-call"
                    ]
                )
                logCodex(
                    "[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(session.tabID) while blocking native tool calls remain active names=\(blockingNativeToolNames.joined(separator: ","))"
                )
                return .skipped
            }

            reconcileTerminalNativeToolItems(snapshot, session: session)
            if probeCorroboratesOpenNativeTool(snapshot, session: session) {
                recordCodexWatchdogProgress(for: session)
                recordCodexWatchdogTransition(
                    "toolExempt",
                    session: session,
                    fields: ["reasonCount": "1"]
                )
                logCodex(
                    "[AgentModeVM][CodexWatchdog] active snapshot corroborated native tool liveness for tab \(session.tabID)"
                )
                return .skipped
            }

            let fingerprint = Self.codexWatchdogProbeFingerprint(snapshot)
            if !snapshot.hasActiveTurn {
                logCodex("[AgentModeVM][CodexWatchdog] stall probe found no active turn for tab \(session.tabID)")
                let activeTurnID = session.codexAuthoritativeActiveTurn?.turnID
                let pendingFailure = await probeController.pendingTurnFailure(
                    turnID: activeTurnID
                )
                guard codexWatchdogAttemptRemainsCurrent(
                    session: session,
                    controller: probeController,
                    expectedRunID: expectedRunID,
                    expectedRunAttemptID: expectedRunAttemptID,
                    expectedProgressGeneration: expectedProgressGeneration,
                    checkpoint: "after-pending-failure"
                ) else {
                    return .skipped
                }
                if let failure = pendingFailure {
                    let recovery = await recoverCodexSignIn(
                        for: session,
                        issue: nil,
                        message: failure.message,
                        sourceController: probeController
                    )
                    guard codexWatchdogAttemptRemainsCurrent(
                        session: session,
                        controller: probeController,
                        expectedRunID: expectedRunID,
                        expectedRunAttemptID: expectedRunAttemptID,
                        expectedProgressGeneration: expectedProgressGeneration,
                        checkpoint: "after-auth-recovery"
                    ) else {
                        return .skipped
                    }
                    if recovery != nil {
                        return .skipped
                    }
                    await finalizeCodexRun(
                        session,
                        turnStatus: .failed,
                        reason: "stall-watchdog-explicit-error",
                        errorMessage: failure.message,
                        notifyOnCompleted: false,
                        deleteDeferredFilesWhenFailureHasNoInFlight: true
                    )
                    await probeController.acknowledgePendingTurnFailure(
                        turnID: activeTurnID,
                        failure: failure
                    )
                    return .skipped
                }
                if ambiguousCodexProbeShouldDefer(
                    fingerprint: fingerprint,
                    kind: "no-active-turn",
                    session: session,
                    referenceDate: referenceDate
                ) {
                    return .skipped
                }
                if expectedRunID == nil {
                    return await settleCodexIdleRecovery(
                        session: session,
                        snapshot: snapshot,
                        threadID: recoveryThreadID,
                        recoveryTurnID: recoveryTurnID,
                        compactionTurnWasReported: compactionTurnWasReported,
                        droppedQueuedSteer: false
                    )
                }
                stallRecoveryReason = .idle
                recordCodexWatchdogTransition(
                    "idleRecoveryStarted",
                    session: session
                )
            } else {
                reconcileCodexReportedWaitingFlags(snapshot.activeFlags, session: session)
                if snapshot.hasPaginatedHistory, snapshot.runtimeStatus.isActive {
                    // The snapshot can't show whether a tool call or a model response is still
                    // running, and a reattach would end it. Codex answered that the turn is
                    // active, so keep waiting.
                    recordCodexWatchdogProgress(for: session)
                    recordCodexWatchdogTransition("activeTurnAnswered", session: session)
                    return .skipped
                }
                guard activeCodexProbeShouldReattach(
                    fingerprint: fingerprint,
                    session: session,
                    referenceDate: referenceDate
                ) else {
                    return .skipped
                }
                guard expectedRunID != nil else {
                    return .unrecoverable(recoveryFailureMessage())
                }
                stallRecoveryReason = .activeReattach
                recordCodexWatchdogTransition(
                    "activeReattachStarted",
                    session: session
                )
            }
        } catch {
            guard codexWatchdogAttemptRemainsCurrent(
                session: session,
                controller: probeController,
                expectedRunID: expectedRunID,
                expectedRunAttemptID: expectedRunAttemptID,
                expectedProgressGeneration: expectedProgressGeneration,
                checkpoint: "after-probe-failure"
            ) else {
                return .skipped
            }
            logCodex("[AgentModeVM][CodexWatchdog] stall probe failed for tab \(session.tabID): \(error.localizedDescription)")
            if ambiguousCodexProbeShouldDefer(
                fingerprint: "probe-failed",
                kind: "probe-failed",
                session: session,
                referenceDate: referenceDate
            ) {
                return .skipped
            }
            guard expectedRunID != nil else {
                return .unrecoverable(recoveryFailureMessage())
            }
            stallRecoveryReason = .probeFailure
            recordCodexWatchdogTransition(
                "probeRecoveryStarted",
                session: session,
                fields: ["kind": "probe-failed"]
            )
        }
        // The stall probe suspends, and a startup can take the claim meanwhile. A sign-in recovery replaces its
        // connection itself, after a refresh that can take minutes.
        guard !hasCodexStartupClaim(for: session),
              codexSignInRecoveriesByTabID[session.tabID]?.failedController != ObjectIdentifier(probeController)
        else { return .skipped }

        guard let runID = expectedRunID else {
            return .unrecoverable(recoveryFailureMessage())
        }
        let recoveryAttemptKey = CodexRecoveryAttemptKey(
            runID: runID,
            runAttemptID: expectedRunAttemptID
        )
        if stallRecoveryReason == .activeReattach {
            guard codexActiveReattachAttemptKeys.insert(recoveryAttemptKey).inserted else {
                setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
                _ = deferCodexWatchdogUntilNextProbeWindow(
                    for: session,
                    reason: "active-reattach-already-attempted"
                )
                recordCodexWatchdogTransition(
                    "activeReattachAlreadyAttempted",
                    session: session
                )
                return .skipped
            }
        } else {
            guard codexRecoveryAttemptKeys.insert(recoveryAttemptKey).inserted else {
                return .unrecoverable(recoveryFailureMessage(recoveryAlreadyAttempted: true))
            }
        }

        let reattachReconciliationToken: UUID? = if stallRecoveryReason == .activeReattach,
                                                    let recoveryTurnID
        {
            beginCodexReattachReconciliation(
                session: session,
                runID: runID,
                runAttemptID: expectedRunAttemptID,
                expectedTurnID: recoveryTurnID,
                expectedTurnKind: recoveryTurnKind
            )
        } else {
            nil
        }
        defer {
            if let reattachReconciliationToken {
                clearCodexReattachReconciliation(
                    for: session.tabID,
                    token: reattachReconciliationToken
                )
            }
        }

        let recoveryStartedAt = Date()
        setRunningStatus("Reconnecting…", source: .reconnect, session: session, urgent: true)
        session.codexLastEventAt = recoveryStartedAt
        recordCodexWatchdogProgress(for: session, at: recoveryStartedAt)
        viewModel?.setAgentRunActive(session.tabID, isActive: true)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)

        // The reconnect gives up the queue before this recovery can end the run.
        let queueHeldSteer = session.codexFallbackQueue.contains(where: \.origin.isMCP)
        // Closing the connection fails a start that Codex hasn't answered. Its send then waits for this
        // task and doesn't give the run up.
        let unansweredStart = codexUnansweredStarts[ObjectIdentifier(probeController)].flatMap {
            $0.controllerGeneration == session.codexControllerGeneration ? $0 : nil
        }
        unansweredStart?.replacement = codexWatchdogRecoveryTokensByTabID[session.tabID].flatMap {
            codexStallWatchdogTasksByTabID.task(for: session.tabID, token: $0)
        }
        let recoveringTurnToken = UUID()
        let recoveringTurn = isCompaction ? nil : CodexRecoveringTurn(
            token: recoveringTurnToken,
            runAttemptID: expectedRunAttemptID,
            threadID: recoveryThreadID,
            turnID: recoveryTurnID,
            isUnanswered: unansweredStart != nil
        )
        codexRecoveringTurnsByTabID[session.tabID] = recoveringTurn
        defer {
            if codexRecoveringTurnsByTabID[session.tabID]?.token == recoveringTurnToken {
                codexRecoveringTurnsByTabID.removeValue(forKey: session.tabID)
            }
        }
        invalidateCodexControllerForReconnect(
            session: session,
            expectedController: probeController,
            source: "stall-watchdog-recovery",
            preserveRunID: true
        )

        let readiness = await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: false,
            allowMissingRolloutFallback: false,
            preserveExistingRunID: true
        )

        if let recoveredController = session.codexController,
           await replayBufferedCodexTurnCompletionIfNeeded(
               reconciliationToken: reattachReconciliationToken,
               session: session,
               controller: recoveredController
           )
        {
            return .recovered
        }

        guard session.runID == runID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.runState.isActive,
              let recoveredController = session.codexController,
              recoveredController.hasActiveThread,
              session.codexConversationID == recoveryThreadID
        else {
            if let failure = readiness.failure {
                return .unrecoverable(failure.isSettled ? nil : failure.message)
            }
            // The old controller is gone, so nobody else ends a run that is still this attempt's.
            return .unrecoverable(recoveryFailureMessage())
        }

        let recoveredAt = Date()
        session.codexLastEventAt = recoveredAt
        recordCodexWatchdogProgress(for: session, at: recoveredAt)

        let recoveredGeneration = session.codexControllerGeneration
        func isStillRecovering() -> Bool {
            session.runID == runID
                && session.activeRunAttemptID == expectedRunAttemptID
                && session.runState.isActive
                && session.codexConversationID == recoveryThreadID
                && session.codexControllerGeneration == recoveredGeneration
                // An event of the new connection can start a sign-in recovery, which then ends the run or resends.
                && codexSignInRecoveriesByTabID[session.tabID]?.failedController != ObjectIdentifier(recoveredController)
        }
        func unverified() -> CodexRecoveryOutcome {
            markCodexReconnectNeeded(for: session, source: "unverified-turn")
            return .unrecoverable(recoveryFailureMessage())
        }

        let recoveredSnapshot: CodexNativeSessionController.ThreadSnapshot
        do {
            recoveredSnapshot = try await recoveredController.readThreadSnapshot(
                includeTurns: true,
                timeout: codexRecoveryProbeTimeout
            )
        } catch {
            logCodex(
                "[AgentModeVM][CodexWatchdog] could not reconcile thread after reconnect for tab \(session.tabID): \(error.localizedDescription)"
            )
            if await replayBufferedCodexTurnCompletionIfNeeded(
                reconciliationToken: reattachReconciliationToken,
                session: session,
                controller: recoveredController
            ) {
                return .recovered
            }
            // Without the read, only a turn that the new connection reported shows that Codex has the message.
            if unansweredStart != nil, isStillRecovering() {
                let reportedTurnID = currentNamedCodexTurnID(session)
                guard reportedTurnID != nil, recoveryTurnID == nil || recoveryTurnID == reportedTurnID else {
                    return unverified()
                }
            }
            updateCodexStallWatchdogState(for: session)
            return .recovered
        }
        if await replayBufferedCodexTurnCompletionIfNeeded(
            reconciliationToken: reattachReconciliationToken,
            session: session,
            controller: recoveredController
        ) {
            return .recovered
        }
        guard isStillRecovering() else { return .skipped }
        let match = recoveringTurn?.match(recoveredSnapshot, reportedID: currentNamedCodexTurnID(session))
            ?? (recoveredSnapshot.hasActiveTurn
                ? .live(recoveredSnapshot.currentTurnID ?? recoveredSnapshot.activeTurnIDs.last)
                : .settle(recoveryTurnID))
        switch match {
        case .unverified:
            return unverified()
        case let .live(liveTurnID):
            session.codexPendingTurnKind = recoveryTurnKind
            _ = installAuthoritativeCodexTurnForStart(
                turnID: liveTurnID,
                session: session,
                sourceController: recoveredController
            )
            if !isCompaction, let liveTurnID, currentNamedCodexTurnID(session) != liveTurnID {
                return unverified()
            }
            if await replayBufferedCodexTurnCompletionIfNeeded(
                reconciliationToken: reattachReconciliationToken,
                session: session,
                controller: recoveredController
            ) {
                return .recovered
            }
            let transition = switch stallRecoveryReason {
            case .activeReattach:
                "activeReattachCompleted"
            case .idle:
                "idleRecoverySuperseded"
            case .probeFailure:
                "probeRecoveryCompleted"
            }
            setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
            recordCodexWatchdogTransition(
                transition,
                session: session
            )
            updateCodexStallWatchdogState(for: session)
            return .recovered
        case let .settle(ownTurnID):
            if let reattachReconciliationToken {
                clearCodexReattachReconciliation(
                    for: session.tabID,
                    token: reattachReconciliationToken
                )
            }
            return await settleCodexIdleRecovery(
                session: session,
                snapshot: recoveredSnapshot,
                threadID: recoveryThreadID,
                recoveryTurnID: ownTurnID,
                compactionTurnWasReported: compactionTurnWasReported,
                droppedQueuedSteer: queueHeldSteer
            )
        }
    }

    private func clearCodexPendingAuthRetryTurn(_ session: AgentTabSession) {
        session.codexPendingAuthRetryTurn = nil
    }

    private func applySuccessfulCodexNativeSend(
        for session: AgentTabSession,
        attachments: [AgentImageAttachment],
        attachmentReservationID: UUID?
    ) async {
        setRunningStatus("Waiting for response…", source: .transport, session: session, urgent: true)
        if case let .reserved(id, _) = session.attachmentTurnState, id == attachmentReservationID {
            viewModel?.stageConsumedAttachmentFilesForDeferredCleanup(attachments, session: session)
            viewModel?.markAttachmentsConsumed(for: session, reservationID: attachmentReservationID)
        }
        updateCodexStallWatchdogState(for: session)
    }

    /// Refreshes an expired sign-in, reconnects and sends the run's message again, then ends the run if
    /// that failed. Returns nil for a failure it can't repair, which its caller settles.
    private func recoverCodexSignIn(
        for session: AgentTabSession,
        issue: CodexNativeSessionController.ServerRequestIssue?,
        message: String,
        sourceController: (any CodexSessionControlling)?
    ) async -> CodexSignInRecoveryEnd? {
        guard session.selectedAgent == .codexExec, session.runState.isActive,
              let failedController = sourceController ?? session.codexController,
              let ownership = session.activeRunOwnership
        else { return nil }
        if let end = await runningCodexSignInRecoveryEnd(for: session, ownership: ownership, failedController: failedController) {
            return end
        }
        // A startup that holds the claim owns its provider response, and reports any auth failure itself.
        guard !hasCodexStartupClaim(for: session) else { return .notOurs }
        guard session.pendingApproval == nil, session.runState != .waitingForApproval else { return nil }
        if let issue {
            guard CodexManagedAuthRecoveryClassifier.isRecoverable(issue: issue) else { return nil }
        } else {
            guard CodexManagedAuthRecoveryClassifier.isRecoverable(message: message) else { return nil }
        }
        guard let retry = session.codexPendingAuthRetryTurn?.retry,
              codexSignInRefreshedAttemptIDs.insert(ownership.attemptID).inserted
        else { return nil }

        setRunningStatus("Refreshing Codex authentication…", source: .reconnect, session: session, urgent: true)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)

        let task = Task { [weak self] () -> CodexSignInRecoveryEnd in
            guard let self else { return .notOurs }
            let end = await resendAfterCodexSignInRefresh(
                for: session,
                ownership: ownership,
                failedController: failedController,
                failureMessage: message
            )
            if codexSignInRecoveriesByTabID[session.tabID]?.ownership == ownership {
                codexSignInRecoveriesByTabID.removeValue(forKey: session.tabID)
            }
            switch end {
            case .resent, .notOurs:
                break
            case .cancelled:
                await finalizeCodexRun(
                    session,
                    turnStatus: .interrupted,
                    reason: "managed-auth-recovery-cancelled",
                    notifyOnCompleted: false,
                    expectedOwnership: ownership
                )
            case let .failed(reason, message, failureReason):
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: reason,
                    errorMessage: message,
                    failureReason: failureReason,
                    notifyOnCompleted: false,
                    deleteDeferredFilesWhenFailureHasNoInFlight: true,
                    expectedOwnership: ownership
                )
            }
            return end
        }
        retry.recovery = task
        codexSignInRecoveriesByTabID[session.tabID] = .init(
            ownership: ownership,
            failedController: ObjectIdentifier(failedController),
            task: task
        )
        return await task.value
    }

    /// Waits for the recovery that already handles a failure of this controller. A failure of the
    /// controller that the recovery installed isn't covered: the run has used its retry, so it ends.
    private func runningCodexSignInRecoveryEnd(
        for session: AgentTabSession,
        ownership: AgentRunOwnership,
        failedController: any CodexSessionControlling
    ) async -> CodexSignInRecoveryEnd? {
        guard let running = codexSignInRecoveriesByTabID[session.tabID],
              running.ownership == ownership,
              running.failedController == ObjectIdentifier(failedController)
        else { return nil }
        return await running.task.value
    }

    private func cancelCodexSignInRecovery(for tabID: UUID) {
        codexSignInRecoveriesByTabID.removeValue(forKey: tabID)?.task.cancel()
    }

    /// Nil when the caller is cancelled, or when the run that the startup of `session` joined ends with
    /// Codex's process. The work itself goes on.
    private func valueUnlessCancelled<Value: Sendable>(
        duringStartupOf session: AgentTabSession? = nil,
        of work: @escaping @MainActor () async -> Value
    ) async -> Value? {
        let (results, continuation) = AsyncStream<Value>.makeStream()
        if let session {
            codexStartupClaimsByTabID[session.tabID]?.leaveWait = { continuation.finish() }
        }
        Task {
            await continuation.yield(work())
            continuation.finish()
        }
        return await results.first { _ in true }
    }

    private func forgetUnansweredCodexStart(
        _ start: CodexUnansweredStart?,
        controller: any CodexSessionControlling
    ) {
        guard codexUnansweredStarts[ObjectIdentifier(controller)] === start else { return }
        codexUnansweredStarts.removeValue(forKey: ObjectIdentifier(controller))
    }

    /// Decides for a start whose request returned late, with a reply or an error. A result that its run
    /// already has comes first. Nil when the run is still open and no watchdog replaced the connection, or
    /// when a sign-in recovery sends the message again, so the send decides itself. A failed run has ended
    /// when this returns.
    private func codexStartDecision(
        for start: CodexUnansweredStart?,
        session: AgentTabSession
    ) async -> CodexStartDecision? {
        guard let start else { return nil }
        func committedDecision() -> CodexStartDecision? {
            guard let revision = session.lastTerminalCommitRevision,
                  revision.ownership == start.ownership,
                  revision.expectedRunID == start.runID
            else { return nil }
            return switch revision.terminalState {
            case .completed: .accepted
            case .cancelled: .cancelled
            default: .failed
            }
        }
        if let decision = committedDecision() {
            return decision
        }
        guard let replacement = start.replacement else { return nil }
        func isStillOpen() -> Bool {
            viewModel?.sessions[session.tabID] === session && session.runState.isActive
                && session.isCurrentRunAttemptForCurrentBinding(start.ownership, expectedRunID: start.runID)
        }
        if isStillOpen() {
            // A stop cancels the send, and the watchdog can still be waiting for the process that its reconnect
            // starts.
            _ = await valueUnlessCancelled { await replacement.value }
        }
        // The watchdog can find that the turn failed because the sign-in expired.
        guard start.signInRetry?.recovery == nil else { return nil }
        if let decision = committedDecision() {
            return decision
        }
        guard isStillOpen() else { return .superseded }
        guard !Task.isCancelled else { return .cancelled }
        if session.codexConversationID == start.threadID, currentNamedCodexTurnID(session) != nil {
            return .accepted
        }
        // A watchdog that was cancelled leaves without a decision.
        markCodexReconnectNeeded(for: session, source: "unconfirmed-start")
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "unconfirmed-start",
            errorMessage: recoveryFailureMessage(),
            notifyOnCompleted: false,
            deleteDeferredFilesWhenFailureHasNoInFlight: true,
            expectedOwnership: start.ownership
        )
        return .failed
    }

    /// The steps of a sign-in recovery. They handle no Codex event, because an event can wait for this
    /// recovery.
    private func resendAfterCodexSignInRefresh(
        for session: AgentTabSession,
        ownership: AgentRunOwnership,
        failedController: any CodexSessionControlling,
        failureMessage: String
    ) async -> CodexSignInRecoveryEnd {
        func isOurs() -> Bool {
            // An archive takes its chats out of their tabs before it ends their runs one by one.
            !Task.isCancelled && session.runState.isActive && session.activeRunOwnership == ownership
                && viewModel?.sessions[session.tabID] === session
        }

        let conversationID = session.codexConversationID
        // Other chats can share the refresh, and it can take minutes when a sign-in is open.
        guard let refresh = await valueUnlessCancelled(of: { [authRecovery] in await authRecovery.refreshManagedAccount() }),
              isOurs()
        else { return .notOurs }
        switch refresh {
        case let .requiresUserLogin(guidance):
            markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-required")
            return .failed(reason: "managed-auth-recovery-required", message: guidance)
        case let .executableUnavailable(message):
            return .failed(reason: "codex-executable-unavailable", message: message)
        case .recovered:
            break
        }

        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: failedController,
            source: "managed-auth-recovery"
        )
        let readiness = await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: false,
            allowMissingRolloutFallback: false
        )
        guard isOurs() else { return .notOurs }
        switch readiness {
        case .startupInProgress:
            // Another startup took the claim while the refresh was suspended. Its controller isn't
            // published, so the message can't be sent on it.
            return .failed(
                reason: "managed-auth-recovery-startup-in-progress",
                message: Self.managedAuthReplayBlockedByStartupMessage
            )
        case .cancelled, .superseded:
            return .failed(
                reason: "managed-auth-recovery-superseded",
                message: Self.managedAuthReplaySupersededMessage
            )
        case .ready, .failed:
            break
        }
        guard let controller = session.codexController,
              controller.hasActiveThread
        else {
            markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-no-controller")
            // The refresh succeeded, so a reconnect that timed out reports the timeout rather than
            // asking the user to sign in.
            let timedOutReconnect = readiness.failure.flatMap { $0.failureReason == .resumeTimedOut ? $0 : nil }
            return .failed(
                reason: "managed-auth-recovery-no-controller",
                message: timedOutReconnect?.message ?? CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage,
                failureReason: timedOutReconnect?.failureReason
            )
        }
        // Another start during the refresh can have opened a new conversation.
        guard session.codexConversationID == conversationID else {
            return .failed(
                reason: "managed-auth-recovery-other-conversation",
                message: Self.managedAuthReplaySupersededMessage
            )
        }
        // A message that joined a turn isn't sent again, because its turn is gone. If Codex refused it
        // meanwhile, no message is left.
        guard let replayTurn = session.codexPendingAuthRetryTurn, replayTurn.expectedTurnID == nil else {
            return .failed(reason: "managed-auth-recovery-steer", message: failureMessage)
        }
        let wasRefused = replayTurn.delivery?.state == .unsent
        var unansweredStart: CodexUnansweredStart?
        func end(for decision: CodexStartDecision) -> CodexSignInRecoveryEnd {
            switch decision {
            case .accepted:
                replayTurn.delivery?.state = .accepted
                return .resent
            case .cancelled:
                return .cancelled
            case .failed, .superseded:
                return .notOurs
            }
        }

        do {
            let hookGateDispatchOwnerToken = try await gateFirstTurnForCodexHooks(
                session: session,
                controller: controller
            )
            var dispatched = false
            defer {
                if let hookGateDispatchOwnerToken {
                    session.finishCodexHookGateOwnerDispatch(
                        token: hookGateDispatchOwnerToken,
                        succeeded: dispatched
                    )
                }
            }
            guard isOurs() else { return .notOurs }
            // Codex can leave the request unanswered. The reconnect stopped the watchdog, or a watchdog
            // that asked for this recovery waits for it, so a new one starts.
            beginTrackedCodexUserTurn(session)
            recordCodexWatchdogProgress(for: session)
            stopCodexStallWatchdog(for: session.tabID)
            // From here on the run's turn is that of the resend.
            codexRecoveringTurnsByTabID.removeValue(forKey: session.tabID)
            updateCodexStallWatchdogState(for: session)
            try await startCodexHookGateOwnerTurn(
                ownerToken: hookGateDispatchOwnerToken,
                controller: controller,
                session: session
            ) {
                // From here on Codex may have the message, so only a refusal returns it.
                replayTurn.delivery?.state = .uncertain
                unansweredStart = CodexUnansweredStart(session)
                codexUnansweredStarts[ObjectIdentifier(controller)] = unansweredStart
                defer { forgetUnansweredCodexStart(unansweredStart, controller: controller) }
                return try await controller.startUserTurn(
                    text: replayTurn.text,
                    images: replayTurn.images,
                    model: replayTurn.model,
                    reasoningEffort: replayTurn.reasoningEffort,
                    serviceTier: replayTurn.serviceTier
                )
            }
            dispatched = true
            if let decision = await codexStartDecision(for: unansweredStart, session: session) {
                return end(for: decision)
            }
            replayTurn.delivery?.state = .accepted
            if isOurs(), session.codexController === controller {
                await applySuccessfulCodexNativeSend(
                    for: session,
                    attachments: replayTurn.images,
                    attachmentReservationID: replayTurn.attachmentReservationID
                )
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            }
            return .resent
        } catch {
            if wasRefused, CodexAppServerClient.isRefusal(error) {
                replayTurn.delivery?.state = .unsent
            }
            if let decision = await codexStartDecision(for: unansweredStart, session: session) {
                return end(for: decision)
            }
            guard isOurs() else { return .notOurs }
            if session.codexController === controller, error is CancellationError {
                return .cancelled
            }
            markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-replay-failed")
            return .failed(
                reason: "managed-auth-recovery-replay-failed",
                message: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage
            )
        }
    }

    @discardableResult
    private func markCodexReconnectNeeded(
        for session: AgentTabSession,
        source: String,
        scheduleSave: Bool = true
    ) -> Bool {
        let wasReconnectNeeded = session.codexNeedsReconnect
        session.codexNeedsReconnect = true
        if !wasReconnectNeeded {
            session.isDirty = true
            if scheduleSave {
                viewModel?.scheduleSave(for: session.tabID)
            }
        }
        logCodex("[AgentModeVM][CodexReconnect] reconnect flag set for tab \(session.tabID) source=\(source) (changed=\(!wasReconnectNeeded))")
        return !wasReconnectNeeded
    }

    private func codexFeatureReconnectSource(
        previous: AgentTabSession.CodexControllerFeatureState?,
        desired: AgentTabSession.CodexControllerFeatureState
    ) -> String {
        guard let previous else { return "feature-state-unknown" }
        if previous.computerUseEnabled != desired.computerUseEnabled {
            return desired.computerUseEnabled ? "computer-use-enabled" : "computer-use-disabled"
        }
        if previous.goalSupportEnabled != desired.goalSupportEnabled {
            return desired.goalSupportEnabled ? "goal-support-enabled" : "goal-support-disabled"
        }
        if previous.reasoningSummariesEnabled != desired.reasoningSummariesEnabled {
            return desired.reasoningSummariesEnabled ? "reasoning-summaries-enabled" : "reasoning-summaries-disabled"
        }
        if previous.memoriesEnabled != desired.memoriesEnabled {
            return desired.memoriesEnabled ? "memories-enabled" : "memories-disabled"
        }
        if previous.capabilities.appsEnabled != desired.capabilities.appsEnabled {
            return desired.capabilities.appsEnabled ? "apps-enabled" : "apps-disabled"
        }
        if previous.capabilities.pluginsEnabled != desired.capabilities.pluginsEnabled {
            return desired.capabilities.pluginsEnabled ? "plugins-enabled" : "plugins-disabled"
        }
        if previous.capabilities.mcpElicitationEnabled != desired.capabilities.mcpElicitationEnabled {
            return desired.capabilities.mcpElicitationEnabled ? "mcp-elicitation-enabled" : "mcp-elicitation-disabled"
        }
        if previous.capabilities.toolSuggestionsEnabled != desired.capabilities.toolSuggestionsEnabled {
            return desired.capabilities.toolSuggestionsEnabled ? "tool-suggestions-enabled" : "tool-suggestions-disabled"
        }
        return "feature-state-unknown"
    }

    /// Clears the five correlated fields that describe one installed Codex controller instance.
    /// `codexController` clears first: its `didSet` rotates the controller generation and
    /// invalidates turn identities before the creation metadata goes away. Caller-specific
    /// lifecycle work — shutdown, event tasks, run IDs, reconnect flags, pending interactions,
    /// tracking — stays with each teardown path.
    private func clearCodexControllerInstanceState(for session: AgentTabSession) {
        // A start staged on this controller can no longer be published.
        discardPendingCodexStart(for: session, controllerID: session.codexController.map(ObjectIdentifier.init))
        abandonCodexFallbackQueueForRetiredCodexController(session: session)
        session.codexController = nil
        session.codexControllerPermissionProfile = nil
        session.codexControllerTaskLabelKind = nil
        session.codexControllerWorkspacePaths = nil
        session.codexControllerFeatureState = nil
    }

    /// Queued follow-ups are pinned to the controller instance that accepted them, so a
    /// retired controller leaves them unclaimable by construction — no later lineage check can
    /// ever match them again. Returning them to the composer is the only disposition that does
    /// not silently drop the user's text.
    private func abandonCodexFallbackQueueForRetiredCodexController(session: AgentTabSession) {
        guard session.codexController != nil,
              !session.codexFallbackQueue.isEmpty
              || session.codexFallbackDispatchInFlight != nil
              || session.codexFallbackHookGateOwnerBlocker != nil
        else { return }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the controller was replaced."
        )
    }

    /// Cancels every tab-scoped background task that watches or drives the
    /// active Codex controller. Callers own semantic teardown — reconnect
    /// marking, queue abandonment, interaction/liveness settlement, shutdown
    /// sequencing, and tool-tracking waits.
    private func cancelCodexTabScopedControllerTasks(for tabID: UUID) {
        cancelCodexIdleShutdown(for: tabID)
        stopCodexStallWatchdog(for: tabID)
        cancelCodexSignInRecovery(for: tabID)
    }

    /// Mechanically retires per-controller runtime state on the session — the
    /// event stream task, watchdog state, and controller-instance metadata —
    /// so every teardown route clears new controller-scoped fields in one place.
    private func clearCodexControllerRuntimeState(
        for session: AgentTabSession,
        cancelEventTask: Bool = true
    ) {
        if cancelEventTask {
            session.codexEventTask?.cancel()
        }
        session.codexEventTask = nil
        session.codexEventTaskRunID = nil
        session.codexLastEventAt = nil
        resetCodexWatchdogState(session)
        clearCodexControllerInstanceState(for: session)
    }

    /// Queues `controller`'s shutdown behind the tab's earlier retirements and returns the task
    /// that finishes once it and `afterShutdown` have run. A controller already claimed by another
    /// retirement is not shut down twice; the tab's latest retirement task is returned instead.
    @discardableResult
    private func retireCodexController(
        _ controller: any CodexSessionControlling,
        tabID: UUID,
        source: String,
        beforeShutdown: (@MainActor () async -> Void)? = nil,
        afterShutdown: (@MainActor () async -> Void)? = nil
    ) -> Task<Void, Never>? {
        codexControllerRetirementClaims = codexControllerRetirementClaims.filter { $0.value.controller != nil }
        let controllerID = ObjectIdentifier(controller)
        if let claimedController = codexControllerRetirementClaims[controllerID]?.controller,
           Self.sameCodexControllerInstance(claimedController, controller)
        {
            logCodex("[AgentModeVM][CodexRetirement] joined existing controller retirement tab=\(tabID) source=\(source)")
            return codexControllerRetirementTaskByTabID[tabID]?.task
        }
        codexControllerRetirementClaims[controllerID] = CodexControllerRetirementClaim(controller: controller)

        let previousTask = codexControllerRetirementTaskByTabID[tabID]?.task
        let generation = UUID()
        let task = Task { @MainActor [weak self] in
            await previousTask?.value
            await beforeShutdown?()
            await controller.shutdown()
            await afterShutdown?()
            guard let self,
                  codexControllerRetirementTaskByTabID[tabID]?.generation == generation
            else {
                return
            }
            codexControllerRetirementTaskByTabID.removeValue(forKey: tabID)
            logCodex("[AgentModeVM][CodexRetirement] completed tab=\(tabID) source=\(source)")
        }
        codexControllerRetirementTaskByTabID[tabID] = (generation: generation, task: task)
        logCodex("[AgentModeVM][CodexRetirement] scheduled tab=\(tabID) source=\(source)")
        return task
    }

    private func awaitCodexControllerRetirement(for tabID: UUID) async {
        while let retirement = codexControllerRetirementTaskByTabID[tabID] {
            await retirement.task.value
        }
    }

    /// The tab's latest controller retirement still running. It waits for the tab's earlier ones.
    func pendingCodexRetirementTask(for tabID: UUID) -> Task<Void, Never>? {
        codexControllerRetirementTaskByTabID[tabID]?.task
    }

    /// Codex work that needs the attached app-server even with no run active: a startup awaiting
    /// its route, a turn starting, running or retrying authentication, a steer being reconciled, or
    /// queued follow-up dispatch.
    func hasCodexWorkInFlight(for session: AgentTabSession) -> Bool {
        hasCodexStartupClaim(for: session)
            || session.codexPendingTurnKind != nil
            || session.codexPendingAuthRetryTurn != nil
            || session.codexAuthoritativeActiveTurn != nil
            || session.codexAnonymousActiveTurn != nil
            || session.codexPendingSteerLifecycleReconciliation != nil
            || !session.codexFallbackQueue.isEmpty
            || session.codexFallbackDispatchInFlight != nil
            || session.codexFallbackPumpTask != nil
            || session.codexFallbackSuccessorRetryTask != nil
    }

    /// Detaches an idle controller and queues its shutdown in one main-actor slice, keeping the
    /// conversation and rollout so the next start resumes the thread in a new app-server. The
    /// retirement task holds everything it cleans up and touches no session state, so a start
    /// admitted once the controller is detached waits for it and is never cleaned up by it. Returns
    /// nil when `expectedController` is no longer the session's controller. Pass `markForReconnect: false`
    /// when the tab changes chats to skip scheduling another save of the tab's earlier chat.
    func beginCodexRetirement(
        _ session: AgentTabSession,
        expectedController: any CodexSessionControlling,
        markForReconnect: Bool = true
    ) -> Task<Void, Never>? {
        guard let controller = session.codexController,
              Self.sameCodexControllerInstance(controller, expectedController)
        else {
            return nil
        }
        let tabID = session.tabID
        let runID = session.runID
        if markForReconnect {
            markCodexReconnectNeeded(for: session, source: "idle-provider-retirement")
        }
        cancelCodexThreadNameSync(for: tabID)
        cancelCodexTabScopedControllerTasks(for: tabID)
        clearCodexControllerRuntimeState(for: session)
        let toolTracking = toolTrackingByTabID.removeValue(forKey: tabID)
        if let runID {
            clearCodexRecoveryAttempt(for: runID)
            session.clearRunID(ifCurrent: runID)
        }
        return retireCodexController(
            controller,
            tabID: tabID,
            source: "idle-provider-retirement",
            afterShutdown: {
                await toolTracking?.stopTracking()
                if let runID {
                    await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
                }
            }
        )
    }

    @discardableResult
    private func invalidateCodexControllerForReconnect(
        session: AgentTabSession,
        expectedController: (any CodexSessionControlling)?,
        source: String,
        cancelEventTask: Bool = true,
        preserveRunID: Bool = false
    ) -> Bool {
        let controllerToShutdown: (any CodexSessionControlling)?
        if let expectedController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, expectedController)
            else {
                return false
            }
            controllerToShutdown = activeController
        } else {
            controllerToShutdown = session.codexController
        }
        markCodexReconnectNeeded(for: session, source: source)
        cancelCodexIdleShutdown(for: session.tabID)
        // The watchdog's recovery can replace several controllers, so this doesn't stop it.
        if codexWatchdogRecoveryTokensByTabID[session.tabID] == nil {
            stopCodexStallWatchdog(for: session.tabID)
        }
        clearCodexControllerRuntimeState(for: session, cancelEventTask: cancelEventTask)
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the controller was replaced."
        )
        if !preserveRunID {
            // Force reset: controller invalidation for reconnect is decided
            // synchronously against the expected controller instance.
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        }
        if let controllerToShutdown {
            retireCodexController(
                controllerToShutdown,
                tabID: session.tabID,
                source: source
            )
        }
        return true
    }

    private func failCodexStartupForWorkspaceResolution(
        session: AgentTabSession,
        error: Error
    ) async -> CodexStartupFailure {
        let message = Self.providerStartupFailureMessage(for: error)
        var failure = CodexStartupFailure(phase: .preparation, message: message, failureReason: .agentError)
        if session.activeRunOwnership != nil, terminalCommitBarrier != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "workspace-resolution",
                errorMessage: message,
                failureReason: failure.failureReason,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
        } else {
            let alreadyReported = session.items.last.map { $0.kind == .error && $0.text == message } ?? false
            if !alreadyReported {
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
            }
            session.runState = .failed
            setRunningStatus(nil, source: nil, session: session)
            viewModel?.setAgentRunActive(session.tabID, isActive: false)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.scheduleSave(for: session.tabID)
        }
        failure.isSettled = true
        #if DEBUG
            if let testWorkspaceResolutionFailurePublicationGate {
                await testWorkspaceResolutionFailurePublicationGate()
            }
        #endif
        return failure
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

    /// Fail-closed teardown for a Codex child whose RepoPrompt MCP routing never confirmed before its
    /// first turn (upstream issue 514). The app-server thread has already started, so the live
    /// controller is torn down — leaving no active thread — and the readiness failure is published as
    /// the run's terminal outcome. The returned failure is marked settled, so the send path neither
    /// dispatches a first turn nor appends a second error.
    ///
    /// Returns nil, changing nothing, when the run, attempt, or controller the start began under
    /// was replaced: that failure is not the successor's to report. The saved thread is never
    /// touched, and stays the next start's resume target.
    private func failCodexStartupForRoutingReadiness(
        session: AgentTabSession,
        error: Error,
        ownership: AgentRunOwnership?,
        expectedController: any CodexSessionControlling,
        expectedRunID: UUID,
        expectedRunAttemptID: UUID?
    ) async -> CodexStartupFailure? {
        guard session.runID == expectedRunID,
              session.activeRunAttemptID == expectedRunAttemptID,
              session.codexController.map({ Self.sameCodexControllerInstance($0, expectedController) }) == true
        else { return nil }
        var failure = CodexStartupFailure.readiness(error, phase: .routingConfirmation)
        let message = failure.message
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: expectedController,
            source: "mcp-routing-readiness",
            preserveRunID: true
        )
        // With no controller left, the saved thread is the next start's resume target; a reconnect
        // flag would only describe the failed start's discarded runtime.
        session.codexNeedsReconnect = false
        if session.activeRunOwnership != nil, terminalCommitBarrier != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "mcp-routing-readiness",
                errorMessage: message,
                failureReason: failure.failureReason,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true,
                expectedOwnership: ownership
            )
        } else {
            session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
            session.runState = .failed
            setRunningStatus(nil, source: nil, session: session)
            viewModel?.setAgentRunActive(session.tabID, isActive: false)
        }
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.scheduleSave(for: session.tabID)
        failure.isSettled = true
        return failure
    }

    private func retireCodexControllerAfterWorkspaceResolutionFailure(
        session: AgentTabSession,
        controller: any CodexSessionControlling
    ) async {
        if let activeController = session.codexController,
           Self.sameCodexControllerInstance(activeController, controller)
        {
            cancelCodexThreadNameSync(for: session.tabID)
            cancelCodexTabScopedControllerTasks(for: session.tabID)
            clearCodexControllerRuntimeState(for: session)
            session.pendingCommandRunningFlushTask?.cancel()
            session.pendingCommandRunningFlushTask = nil
            session.pendingCommandRunningByKey.removeAll()
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-up was cancelled because the workspace root became unavailable."
            )
            resetTrackedCodexTurns(session)
            session.pendingCodexComputerUseActivation = nil
            clearCodexPendingInteractions(in: session)
            clearCodexNativeToolLiveness(session)
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "workspace-resolution-failure",
                beforeShutdown: { [weak self, weak session] in
                    guard let self, let session else { return }
                    await stopCodexToolTrackingAndWait(for: session)
                }
            )
        } else {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "stale-workspace-resolution-failure"
            )
        }
        await awaitCodexControllerRetirement(for: session.tabID)
    }

    /// Makes the tab's Codex native session ready and reports why it could not be. Failures are
    /// returned rather than appended to the transcript: the caller that owns the run decides how
    /// the failure settles, except where `CodexStartupFailure.isSettled` says this path already
    /// committed it.
    ///
    /// `@discardableResult` keeps source compatibility only; a caller the user can see must
    /// consume the outcome.
    ///
    /// The outermost call takes the tab's startup claim, and its recursive calls pass
    /// `startupClaimToken`; any other caller gets `.startupInProgress` until the claim is released.
    /// `deferPublicationUntilRouting` stages a successful start instead of publishing it, so that
    /// the enclosing routing wait publishes it only once the run's MCP route is confirmed.
    /// `preserveExistingRunID` is for the watchdog, which reconnects a run that is still open. The start
    /// must then also resume the saved thread, and fails if Codex opens any other.
    /// `joinedRun` is the open run that the caller only adds to. The caller leaves that run open after a
    /// failure, so this ends it if Codex's process exits.
    @discardableResult
    func ensureCodexNativeSession(
        session: AgentTabSession,
        policyAlreadyInstalled: Bool = false,
        deferPublicationUntilRouting: Bool = false,
        allowMissingRolloutFallback: Bool = true,
        deferReconnectForCurrentActiveTurn: Bool = false,
        preserveExistingRunID: Bool = false,
        skipResumeWhenNoPriorCodexHistory: Bool = false,
        semanticRunState: AgentSessionRunState? = nil,
        joinedRun: AgentRunOwnership? = nil,
        startupClaimToken: UUID? = nil
    ) async -> CodexNativeReadinessOutcome {
        let managedSessionFence = CodexManagedSessionFence.shared
        let sessionInstallationToken = managedSessionFence.capturePublicationToken()
        guard session.selectedAgent == .codexExec else { return .superseded }
        guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken) else {
            return .failed(Self.managedSessionFencedStartupFailure)
        }
        let sessionID = ObjectIdentifier(session)
        let claimToken: UUID
        let ownsClaim: Bool
        if let claim = codexStartupClaimsByTabID[session.tabID], claim.sessionID == sessionID {
            guard startupClaimToken == claim.token else { return .startupInProgress }
            claimToken = claim.token
            ownsClaim = false
        } else {
            // A recursive call whose startup already released its claim has nothing left to start.
            guard startupClaimToken == nil else { return .superseded }
            claimToken = UUID()
            codexStartupClaimsByTabID[session.tabID] = .init(sessionID: sessionID, token: claimToken, joinedRun: joinedRun)
            ownsClaim = true
        }
        defer {
            if ownsClaim, codexStartupClaimsByTabID[session.tabID]?.token == claimToken {
                codexStartupClaimsByTabID.removeValue(forKey: session.tabID)
            }
        }
        // A start staged by a startup that has since ended can never be published; retiring its
        // controller keeps the unrouted thread from being reused.
        if ownsClaim, let orphan = pendingCodexStartsByTabID[session.tabID], orphan.sessionID == sessionID {
            discardPendingCodexStart(for: session)
            retireUncommittedCodexControllerIfInstalled(
                for: session,
                pending: orphan,
                source: "orphaned-uncommitted-start"
            )
        }
        let runAttemptIDAtEntry = session.activeRunAttemptID
        let runOwnershipAtEntry = session.activeRunOwnership
        let effectiveRunState = semanticRunState ?? session.runState
        cancelCodexIdleShutdown(for: session.tabID)

        if session.codexNeedsReconnect,
           let activeController = session.codexController,
           activeController.hasActiveThread
        {
            guard !deferReconnectForCurrentActiveTurn else {
                logCodex("[AgentModeVM][CodexReconnect] deferring reconnect for tab \(session.tabID) until the active Codex thread goes idle")
                if let runID = session.runID {
                    await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
                }
                #if DEBUG
                    await testReadySessionToolTrackingGate?()
                #endif
                return await codexReadinessOutcomeAfterStartup(session: session, runAttemptID: runAttemptIDAtEntry, joinedRun: joinedRun)
            }
            if invalidateCodexControllerForReconnect(
                session: session,
                expectedController: activeController,
                source: "idle-controller-reconnect",
                preserveRunID: preserveExistingRunID
            ) {
                return await ensureCodexNativeSession(
                    session: session,
                    policyAlreadyInstalled: policyAlreadyInstalled,
                    deferPublicationUntilRouting: deferPublicationUntilRouting,
                    allowMissingRolloutFallback: allowMissingRolloutFallback,
                    preserveExistingRunID: preserveExistingRunID,
                    skipResumeWhenNoPriorCodexHistory: false,
                    semanticRunState: semanticRunState,
                    joinedRun: joinedRun,
                    startupClaimToken: claimToken
                )
            }
        }

        var currentTaskLabelKind = session.mcpControlContext?.taskLabelKind
        var controllerPermissionProfile = session.permissionProfile
        var runtimeWorkspacePaths: CodexRuntimeWorkspacePaths
        do {
            runtimeWorkspacePaths = try runtimeWorkspacePathsProvider(session)
        } catch {
            let controllerToShutdown = session.codexController
            let failure = await failCodexStartupForWorkspaceResolution(session: session, error: error)
            if let controllerToShutdown {
                await retireCodexControllerAfterWorkspaceResolutionFailure(
                    session: session,
                    controller: controllerToShutdown
                )
            }
            return .failed(failure)
        }
        let wantsGoalSupport = CodexGoalSupport.isEnabled
        let wantsReasoningSummaries = CodexReasoningSummaries.isEnabled
        let wantsMemories = CodexMemories.isEnabled
        let wantsCapabilities = codexCapabilitiesForLaunch(session.isMCPRelated)
        let codexComputerUseFeatureEnabled = CodexComputerUseWorkflow.isEnabled
        if !codexComputerUseFeatureEnabled {
            session.pendingCodexComputerUseActivation = nil
        }
        var wantsComputerUse = session.wantsCodexComputerUseForNextTurn && codexComputerUseFeatureEnabled
        var desiredFeatureState = AgentTabSession.CodexControllerFeatureState(
            computerUseEnabled: wantsComputerUse,
            goalSupportEnabled: wantsGoalSupport,
            reasoningSummariesEnabled: wantsReasoningSummaries,
            memoriesEnabled: wantsMemories,
            capabilities: wantsCapabilities
        )
        if let existingController = session.codexController,
           session.codexControllerFeatureState != desiredFeatureState
        {
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: codexFeatureReconnectSource(
                    previous: session.codexControllerFeatureState,
                    desired: desiredFeatureState
                )
            )
        }
        // A controller with no recorded pair keys as nil/nil — the shape of a session without
        // any workspace — so it is only replaced when the runtime pair actually differs.
        if let existingController = session.codexController,
           session.codexControllerWorkspacePaths ?? .uniform(nil) != runtimeWorkspacePaths
        {
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: "workspace-path-change"
            )
        }
        if let existingController = session.codexController,
           let existingProfile = session.codexControllerPermissionProfile,
           existingProfile != controllerPermissionProfile || session.codexControllerTaskLabelKind != currentTaskLabelKind
        {
            let source = existingProfile != controllerPermissionProfile
                ? "permission-profile-change"
                : "task-label-kind-change"
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: existingController,
                source: source
            )
        }

        let runID: UUID = {
            if preserveExistingRunID, let existingRunID = session.runID {
                return existingRunID
            }
            if let existingController = session.codexController {
                _ = existingController
                if let existingRunID = session.runID {
                    return existingRunID
                }
            }
            // An accepted start reserved its run ID so cancellation before this point settles
            // under the start's own identity; the fresh process run must use that same ID.
            if let reservedRunID = session.reservedRunIDForCurrentStartupAttempt,
               session.runID == nil || session.runID == reservedRunID
            {
                if session.runID == nil {
                    session.installRunID(reservedRunID)
                }
                return reservedRunID
            }
            return AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        }()

        func prepareCodexController() async -> CodexControllerPreparation {
            #if DEBUG
                if codexControllerRetirementTaskByTabID[session.tabID] != nil {
                    test_controllerPreparationWillAwaitRetirement?(session.tabID)
                }
            #endif
            func ownsRun() -> Bool {
                session.selectedAgent == .codexExec
                    && session.runID == runID
                    && session.activeRunAttemptID == runAttemptIDAtEntry
            }
            // A stopped run leaves this wait early and releases the startup claim, so the next message
            // isn't turned away. That message's own startup waits for the old process.
            if codexControllerRetirementTaskByTabID[session.tabID] != nil {
                _ = await valueUnlessCancelled { await self.awaitCodexControllerRetirement(for: session.tabID) }
            }
            if ownsRun() {
                await awaitCodexControllerRetirement(for: session.tabID)
            }
            guard ownsRun() else {
                logCodex("[AgentModeVM][CodexRetirement] replacement abandoned after state changed tab=\(session.tabID) run=\(runID)")
                return .stopped(.superseded)
            }
            guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken) else {
                return .stopped(.managedSessionFenced)
            }

            let refreshedWorkspacePaths: CodexRuntimeWorkspacePaths
            do {
                refreshedWorkspacePaths = try runtimeWorkspacePathsProvider(session)
            } catch {
                let controllerToShutdown = session.codexController
                let failure = await failCodexStartupForWorkspaceResolution(session: session, error: error)
                if let controllerToShutdown {
                    await retireCodexControllerAfterWorkspaceResolutionFailure(
                        session: session,
                        controller: controllerToShutdown
                    )
                }
                return .stopped(.workspaceResolutionFailed(failure))
            }
            let refreshedTaskLabelKind = session.mcpControlContext?.taskLabelKind
            let refreshedPermissionProfile = session.permissionProfile
            let refreshedComputerUseFeatureEnabled = CodexComputerUseWorkflow.isEnabled
            if !refreshedComputerUseFeatureEnabled {
                session.pendingCodexComputerUseActivation = nil
            }
            let refreshedWantsComputerUse = session.wantsCodexComputerUseForNextTurn
                && refreshedComputerUseFeatureEnabled
            let refreshedFeatureState = AgentTabSession.CodexControllerFeatureState(
                computerUseEnabled: refreshedWantsComputerUse,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled,
                capabilities: codexCapabilitiesForLaunch(session.isMCPRelated)
            )

            if let existingController = session.codexController,
               session.codexControllerWorkspacePaths ?? .uniform(nil) != refreshedWorkspacePaths
               || session.codexControllerPermissionProfile != refreshedPermissionProfile
               || session.codexControllerTaskLabelKind != refreshedTaskLabelKind
               || session.codexControllerFeatureState != refreshedFeatureState
            {
                guard invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: existingController,
                    source: "state-change-during-controller-retirement",
                    preserveRunID: true
                ) else {
                    return .stopped(.superseded)
                }
                return await prepareCodexController()
            }

            runtimeWorkspacePaths = refreshedWorkspacePaths
            currentTaskLabelKind = refreshedTaskLabelKind
            controllerPermissionProfile = refreshedPermissionProfile
            wantsComputerUse = refreshedWantsComputerUse
            desiredFeatureState = refreshedFeatureState

            if session.codexController == nil {
                let controller = codexControllerFactory(
                    runID,
                    session.tabID,
                    windowID,
                    runtimeWorkspacePaths,
                    controllerPermissionProfile,
                    currentTaskLabelKind,
                    wantsComputerUse,
                    desiredFeatureState.capabilities
                )
                guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken) else {
                    logCodex("[AgentModeVM][CodexLogout] retiring controller created after managed sign-out invalidated its session token tab=\(session.tabID)")
                    await controller.shutdown()
                    return .stopped(.managedSessionFenced)
                }
                session.codexController = controller
                session.codexControllerPermissionProfile = controllerPermissionProfile
                session.codexControllerTaskLabelKind = currentTaskLabelKind
                session.codexControllerWorkspacePaths = runtimeWorkspacePaths
                session.codexControllerFeatureState = desiredFeatureState
            }
            guard let controller = session.codexController,
                  managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken)
            else {
                return .stopped(session.codexController == nil ? .superseded : .managedSessionFenced)
            }
            controller.ensureEventsStreamReady()
            if session.codexEventTask == nil || session.codexEventTaskRunID != runID {
                session.codexEventTask?.cancel()
                logCodex("[AgentModeVM] Setting up codex event listener task")
                // Capture run identity at task start for stale-task protection.
                let taskRunID = runID
                session.codexEventTaskRunID = taskRunID
                session.codexEventTask = Task { [weak self, weak session] in
                    guard let self, let session else {
                        return
                    }
                    logCodex("[AgentModeVM] Event task: starting to iterate controller.events")
                    for await event in controller.events {
                        guard !Task.isCancelled else { break }
                        // Guard against stale events from a previous run reaching a new session.
                        guard session.runID == taskRunID,
                              let activeController = session.codexController,
                              Self.sameCodexControllerInstance(activeController, controller)
                        else {
                            break
                        }
                        logCodex("[AgentModeVM] Event task: received event \(event)")
                        await handleCodexNativeEvent(event, session: session, sourceController: controller)
                    }
                    logCodex("[AgentModeVM] Event task: events stream ended")

                    // --- Stream ended without an explicit terminal event ---
                    // If the task was cancelled (intentional teardown) or run has moved on, do nothing.
                    guard !Task.isCancelled, session.runID == taskRunID else { return }

                    // An idle `/goal` marks the session as running without a run to end.
                    guard session.runState.isActive, let ownership = session.activeRunOwnership else {
                        guard invalidateCodexControllerForReconnect(
                            session: session,
                            expectedController: controller,
                            source: "unexpected-stream-end",
                            cancelEventTask: false,
                            // Stop needs the run ID while the session still counts as running.
                            preserveRunID: session.runState.isActive
                        ) else {
                            return
                        }
                        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                        viewModel?.scheduleSave(for: session.tabID)
                        return
                    }

                    // Each chat has its own Codex process, so the turn ended with it, and the next
                    // message resumes the thread in a new one. A startup that joined no run holds the
                    // claim for a caller that ends the run itself.
                    if let claim = codexStartupClaimsByTabID[session.tabID], claim.sessionID == ObjectIdentifier(session),
                       claim.joinedRun != ownership
                    {
                        return
                    }
                    await endRunOfExitedCodexProcess(
                        session,
                        ownership: ownership,
                        controller: controller,
                        cancelEventTask: false
                    )
                }
            }
            return .prepared(controller)
        }
        if case let .stopped(stop) = await prepareCodexController() {
            return stop.readinessOutcome
        }

        let hasActiveThread = session.codexController?.hasActiveThread == true

        let requiresTransportStart = !hasActiveThread || session.codexNeedsReconnect
        let shouldBootstrapSessionInitialization = effectiveRunState.isActive || requiresTransportStart
        let hasLiveRunRoute = shouldManageCodexTooling
            ? (viewModel?.hasLiveRunRouteInCurrentMCPServer(runID) ?? false)
            : true
        let shouldForceReconnectForMissingLiveRoute = shouldManageCodexTooling
            && shouldBootstrapSessionInitialization
            && hasActiveThread
            && !requiresTransportStart
            && !hasLiveRunRoute
        if shouldForceReconnectForMissingLiveRoute {
            logCodex("[AgentModeVM][CodexReconnect] forcing reconnect for tab \(session.tabID) because run \(runID) has cached tool policy but no live MCP route")
            let expectedController = session.codexController
            _ = invalidateCodexControllerForReconnect(
                session: session,
                expectedController: expectedController,
                source: "missing-live-route",
                preserveRunID: preserveExistingRunID
            )
            return await ensureCodexNativeSession(
                session: session,
                policyAlreadyInstalled: policyAlreadyInstalled,
                deferPublicationUntilRouting: deferPublicationUntilRouting,
                allowMissingRolloutFallback: allowMissingRolloutFallback,
                preserveExistingRunID: preserveExistingRunID,
                skipResumeWhenNoPriorCodexHistory: skipResumeWhenNoPriorCodexHistory,
                semanticRunState: semanticRunState,
                joinedRun: joinedRun,
                startupClaimToken: claimToken
            )
        }
        // The lease-holding call below recurses with `policyAlreadyInstalled`, so the inner call
        // doesn't install a second lease.
        let shouldInstallPolicy = shouldManageCodexTooling
            && shouldBootstrapSessionInitialization
            && !policyAlreadyInstalled
            && requiresTransportStart
        let shouldWaitForRouting = requiresTransportStart
        if shouldInstallPolicy {
            let allowsAgentExternalControlTools = session.mcpControlContext != nil && session.parentSessionID == nil
            guard let lease = makeCodexRunLease(
                tabID: session.tabID,
                runID: runID,
                taskLabelKind: session.mcpControlContext?.taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools
            ) else {
                return .failed(CodexStartupFailure(
                    phase: .leaseAcquisition,
                    message: "Codex startup failed: no MCP bootstrap lease could be created for this run.",
                    failureReason: .agentError
                ))
            }
            do {
                try await lease.requireAcquired()
            } catch is CancellationError {
                return .cancelled
            } catch {
                logCodex("[AgentModeVM][CodexBootstrap] lease acquisition failed for tab \(session.tabID) run \(runID): \(error)")
                return .failed(.readiness(error, phase: .leaseAcquisition))
            }

            await lease.providerInitializationStarted(provider: AgentProviderKind.codexExec.rawValue)
            // The wait for the lease can outlast the process, and nothing may start another one for a run that
            // has ended.
            guard !runWasEndedByCodexProcessExit(joinedRun, in: session) else {
                await lease.failAndRelease()
                return .superseded
            }
            session.codexNativeStartupDisposition = nil
            // Only a start whose routing wait runs is staged. An inactive caller awaits no routing and
            // publishes its start as it always has. Without the caller's run ID, recovery takes a
            // reconnect that timed out for a stale one and never ends the run.
            let defersPublication = effectiveRunState.isActive
            let nativeStartup = await ensureCodexNativeSession(
                session: session,
                policyAlreadyInstalled: true,
                deferPublicationUntilRouting: defersPublication,
                allowMissingRolloutFallback: allowMissingRolloutFallback,
                preserveExistingRunID: preserveExistingRunID,
                skipResumeWhenNoPriorCodexHistory: skipResumeWhenNoPriorCodexHistory,
                semanticRunState: effectiveRunState,
                joinedRun: joinedRun,
                startupClaimToken: claimToken
            )

            let pendingStart = pendingCodexStartsByTabID[session.tabID].flatMap { $0.sessionID == sessionID ? $0 : nil }
            let providerReady: Bool = {
                guard defersPublication, case .ready = nativeStartup, let pendingStart else { return false }
                return pendingStart.runID == runID
                    && pendingStart.runAttemptID == runAttemptIDAtEntry
                    && codexStartupIdentityIsCurrent(
                        for: session,
                        runID: runID,
                        runAttemptID: runAttemptIDAtEntry,
                        controllerID: pendingStart.controllerID,
                        controllerGeneration: pendingStart.controllerGeneration
                    )
                    && session.codexController?.hasActiveThread == true
            }()
            await lease.providerInitializationCompleted(
                provider: AgentProviderKind.codexExec.rawValue,
                outcome: providerReady ? "ready" : (Task.isCancelled ? "cancelled" : "failed")
            )
            guard defersPublication else {
                // Startup failure path: avoid holding the global gate waiting for
                // routing, which can add visible latency before the next user send.
                await lease.failAndRelease()
                return nativeStartup
            }
            guard providerReady,
                  let pendingStart,
                  let expectedController = session.codexController,
                  ObjectIdentifier(expectedController) == pendingStart.controllerID,
                  codexStartupIdentityIsCurrent(
                      for: session,
                      runID: runID,
                      runAttemptID: runAttemptIDAtEntry,
                      controllerID: pendingStart.controllerID,
                      controllerGeneration: pendingStart.controllerGeneration
                  )
            else {
                // A start this startup can no longer publish is dropped with its controller, and the
                // gate is released without waiting for routing; a staged `.ready` never leaves here.
                discardPendingCodexStart(for: session)
                if let pendingStart {
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        source: "uncommitted-start-not-ready"
                    )
                }
                await lease.failAndRelease()
                if case .ready = nativeStartup {
                    return .superseded
                }
                return nativeStartup
            }

            let expectedControllerID = pendingStart.controllerID
            if shouldWaitForRouting {
                do {
                    try await lease.requireRouting(
                        timeoutMs: codexLeaseRoutingTimeoutMs,
                        beforeRoutingCleanup: { [weak self, weak session] in
                            guard let self, let session else { return false }
                            let startIsCurrent = {
                                !Task.isCancelled
                                    && self.codexStartupIdentityIsCurrent(
                                        for: session,
                                        runID: runID,
                                        runAttemptID: runAttemptIDAtEntry,
                                        controllerID: expectedControllerID,
                                        controllerGeneration: pendingStart.controllerGeneration
                                    )
                                    && managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken)
                            }
                            guard startIsCurrent() else { return false }
                            // Checked inside the lease, so a `.routed` outcome that does not belong to
                            // this controller's process is revoked rather than left for another one.
                            guard await routeOwnerValidator(expectedController, runID, windowID, session.tabID) else {
                                let expectedPID = await expectedController.routingProcessID()
                                logCodex("[AgentModeVM][CodexBootstrap] route owner rejected for tab \(session.tabID) run \(runID) expectedPID=\(expectedPID.map { String($0) } ?? "nil")")
                                return false
                            }
                            return startIsCurrent()
                        }
                    )
                    guard managedSessionFence.allowsCodexSessionInstallation(sessionInstallationToken),
                          commitPendingCodexStart(for: session, runID: runID)
                    else {
                        discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                        var failure: CodexStartupFailure?
                        if !Task.isCancelled, session.activeRunOwnership == runOwnershipAtEntry {
                            failure = await failCodexStartupForRoutingReadiness(
                                session: session,
                                error: CodexAppServerClient.ClientError.invalidResponse,
                                ownership: runOwnershipAtEntry,
                                expectedController: expectedController,
                                expectedRunID: runID,
                                expectedRunAttemptID: runAttemptIDAtEntry
                            )
                        }
                        retireUncommittedCodexControllerIfInstalled(
                            for: session,
                            pending: pendingStart,
                            source: "uncommitted-routing-or-attempt"
                        )
                        if let failure {
                            return .failed(failure)
                        }
                        return Task.isCancelled ? .cancelled : .superseded
                    }
                    await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
                } catch is CancellationError {
                    // A cancelled routing wait is an ordinary run cancellation, not a fail-closed
                    // readiness failure, and requireRouting has already released the gate, one-shot
                    // policy, and routing waiter. The staged thread is still dropped with its controller.
                    discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        source: "mcp-routing-cancelled"
                    )
                    logCodex("[AgentModeVM][CodexBootstrap] routing wait cancelled for tab \(session.tabID) run \(runID)")
                    return .cancelled
                } catch {
                    // Fail closed: RepoPrompt MCP routing was never confirmed for this run, so the
                    // child cannot be trusted to hold RepoPrompt tools and must not reach its first
                    // turn. requireRouting has already released the gate, one-shot policy, and routing
                    // waiter; drop the staged thread, tear down its controller, and publish the readiness
                    // failure as the run's terminal outcome so the parent sees a failed start instead of
                    // a tool-less child.
                    logCodex("[AgentModeVM][CodexBootstrap] routing wait failed for tab \(session.tabID) run \(runID): \(error)")
                    discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                    var failure: CodexStartupFailure?
                    if session.activeRunOwnership == runOwnershipAtEntry {
                        failure = await failCodexStartupForRoutingReadiness(
                            session: session,
                            error: error,
                            ownership: runOwnershipAtEntry,
                            expectedController: expectedController,
                            expectedRunID: runID,
                            expectedRunAttemptID: runAttemptIDAtEntry
                        )
                    }
                    retireUncommittedCodexControllerIfInstalled(
                        for: session,
                        pending: pendingStart,
                        source: "uncommitted-routing-failure"
                    )
                    if let failure {
                        return .failed(failure)
                    }
                    return .superseded
                }
            } else {
                discardPendingCodexStart(for: session, controllerID: expectedControllerID)
                retireUncommittedCodexControllerIfInstalled(
                    for: session,
                    pending: pendingStart,
                    source: "uncommitted-no-routing-wait"
                )
                await lease.releaseWithoutRoutingWait()
            }
            return await codexReadinessOutcomeAfterStartup(session: session, runAttemptID: runAttemptIDAtEntry, joinedRun: joinedRun)
        }
        guard requiresTransportStart else {
            let readyController = session.codexController
            let readyControllerGeneration = session.codexControllerGeneration
            let readyProcessRunID = session.runID
            // An already-ready controller has no unpublished start for this claim to protect.
            // Release before tracking can suspend so a completed run's successor can start.
            if ownsClaim, codexStartupClaimsByTabID[session.tabID]?.token == claimToken {
                codexStartupClaimsByTabID.removeValue(forKey: session.tabID)
            }
            await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
            #if DEBUG
                if let testReadySessionToolTrackingGate {
                    await testReadySessionToolTrackingGate()
                }
            #endif
            if hasCodexStartupClaim(for: session)
                || pendingCodexStartsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
            {
                return .startupInProgress
            }
            guard session.activeRunAttemptID == runAttemptIDAtEntry,
                  session.runID == readyProcessRunID,
                  session.codexControllerGeneration == readyControllerGeneration,
                  let readyController,
                  let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, readyController),
                  activeController.hasActiveThread
            else {
                return .superseded
            }
            return await codexReadinessOutcomeAfterStartup(session: session, runAttemptID: runAttemptIDAtEntry, joinedRun: joinedRun)
        }

        let preferenceGenerationAtStart = session.codexToolPreferencesGeneration
        let selection = effectiveCodexSelection(for: session)
        let basePrompt = SystemPromptService.agentModePrompt(
            agentKind: .codexExec,
            taskLabelKind: session.mcpControlContext?.taskLabelKind,
            codeMapsDisabled: GlobalSettingsStore.shared.globalCodeMapsDisabled()
        )
        let existingRef = Self.codexResumeCandidate(
            for: session,
            skipResumeWhenNoPriorCodexHistory: skipResumeWhenNoPriorCodexHistory
        )
        guard let startController = session.codexController else {
            return await codexReadinessOutcomeAfterStartup(session: session, runAttemptID: runAttemptIDAtEntry, joinedRun: joinedRun)
        }
        let startControllerGeneration = session.codexControllerGeneration
        // The controller whose start produced the error the catch below reports.
        var failedCandidateController: (any CodexSessionControlling)? = startController
        var failedCandidateControllerGeneration = startControllerGeneration
        // Whether a start on `controller` still belongs to the run, attempt, and controller it
        // began under.
        func startIsCurrent(on controller: any CodexSessionControlling, generation: UUID) -> Bool {
            codexStartupIdentityIsCurrent(
                for: session,
                runID: runID,
                runAttemptID: runAttemptIDAtEntry,
                controllerID: ObjectIdentifier(controller),
                controllerGeneration: generation
            )
        }
        // Stages a successful start for the enclosing routing wait, or publishes it when no routing
        // wait encloses it. A start that no longer belongs to its run, attempt, and controller is
        // neither: a staged one's controller is retired, since its thread was never published.
        func completeStart(
            _ result: CodexNativeSessionStartResult,
            on controller: any CodexSessionControlling,
            generation: UUID
        ) async -> CodexNativeReadinessOutcome {
            // Another thread can't show what became of the open run's message.
            if preserveExistingRunID, startIsCurrent(on: controller, generation: generation) {
                let resumedThreadID = existingRef?.conversationID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !resumedThreadID.isEmpty, result.sessionRef?.conversationID == resumedThreadID else {
                    _ = invalidateCodexControllerForReconnect(
                        session: session,
                        expectedController: controller,
                        source: "resumed-another-thread",
                        preserveRunID: true
                    )
                    return .failed(CodexStartupFailure(
                        phase: .threadIdentity,
                        message: recoveryFailureMessage(),
                        failureReason: .agentError
                    ))
                }
            }
            if deferPublicationUntilRouting {
                guard stageCodexNativeSessionStartResult(
                    result,
                    for: session,
                    preferenceGeneration: preferenceGenerationAtStart,
                    runID: runID,
                    runAttemptID: runAttemptIDAtEntry,
                    controller: controller,
                    controllerGeneration: generation
                ) else {
                    if session.codexControllerGeneration == generation,
                       session.codexController.map({ Self.sameCodexControllerInstance($0, controller) }) == true
                    {
                        _ = invalidateCodexControllerForReconnect(
                            session: session,
                            expectedController: controller,
                            source: "stale-uncommitted-start",
                            preserveRunID: true
                        )
                    }
                    return .superseded
                }
            } else {
                guard startIsCurrent(on: controller, generation: generation) else { return .superseded }
                applyCodexNativeSessionStartResult(
                    result,
                    to: session,
                    preferenceGenerationAtStart: preferenceGenerationAtStart
                )
                await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: runID)
            }
            return await codexReadinessOutcomeAfterStartup(session: session, runAttemptID: runAttemptIDAtEntry, joinedRun: joinedRun)
        }
        // The failure handling tells a failed fresh attempt from a failed resume by the error's type, so
        // every error leaves here as it was thrown.
        func startCandidate(
            _ controller: any CodexSessionControlling,
            generation: UUID
        ) async throws -> CodexNativeReadinessOutcome {
            let result = try await startCodexNativeSession(
                controller: controller,
                existingRef: existingRef,
                baseInstructions: basePrompt,
                model: selection.model,
                reasoningEffort: selection.reasoningEffort,
                serviceTier: selection.serviceTier,
                allowMissingRolloutFallback: allowMissingRolloutFallback,
                canRetryWithoutResume: { error in
                    startIsCurrent(on: controller, generation: generation)
                        && (joinedRun == nil || !Self.startShowsCodexProcessExit(on: controller, error: error))
                }
            )
            return await completeStart(result, on: controller, generation: generation)
        }
        // A start's failure belongs to the controller and attempt it began under. Once either was
        // replaced while the start was suspended, the failure is obsolete: it reports superseded
        // and neither retires nor marks for reconnect the controller that replaced it. A candidate
        // that was only cleared has no replacement to protect, so its failure is still reported, unless
        // the chat left Codex.
        func failedCandidateIsCurrent() -> Bool {
            guard session.selectedAgent == .codexExec,
                  session.activeRunAttemptID == runAttemptIDAtEntry
            else { return false }
            guard let installed = session.codexController else {
                // Clearing an idle session's controller can clear its run ID as well.
                return session.runID == nil || session.runID == runID
            }
            guard session.runID == runID,
                  let candidate = failedCandidateController,
                  session.codexControllerGeneration == failedCandidateControllerGeneration
            else { return false }
            return Self.sameCodexControllerInstance(installed, candidate)
        }
        // A timed-out start retires the installed controller; a failure that leaves its controller
        // unusable retires that controller. Anything else, or a controller that is no longer
        // installed, leaves the session to reconnect on its next start.
        func retireOrMarkFailedStartup(
            error: Error,
            candidate: (any CodexSessionControlling)?,
            timeoutSource: String
        ) {
            let invalidatedFailedController = if CodexAppServerClient.isTimeoutError(error) {
                invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: session.codexController,
                    source: timeoutSource,
                    preserveRunID: preserveExistingRunID
                )
            } else if CodexStartupFailure.retiresFailedController(error) {
                invalidateCodexControllerForReconnect(
                    session: session,
                    expectedController: candidate,
                    source: "unusable-startup-controller",
                    preserveRunID: true
                )
            } else {
                false
            }
            if !invalidatedFailedController {
                markCodexReconnectNeeded(for: session, source: "ensure-error")
            }
        }
        do {
            return try await startCandidate(startController, generation: startControllerGeneration)
        } catch {
            guard failedCandidateIsCurrent() else { return .superseded }
            if let ended = await endJoinedRunIfCodexProcessExited(joinedRun, in: session, on: startController, startError: error) {
                return ended
            }
            // What Codex or the controller reported last. It decides whether the controller is
            // retired and whether the start timed out.
            var controllerError: Error = error
            // What the user sees instead when a refresh couldn't restore the sign-in.
            var signInGuidance: Error?
            if session.runState.isActive,
               CodexManagedAuthRecoveryClassifier.isRecoverable(message: error.localizedDescription),
               codexSignInRefreshedAttemptIDs.insert(runAttemptIDAtEntry ?? runID).inserted
            {
                setRunningStatus("Refreshing Codex authentication…", source: .reconnect, session: session, urgent: true)
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                // The refresh can take minutes. A stopped run leaves it early and releases the startup claim,
                // so the next message isn't turned away. A cancelled start whose run goes on needs the result.
                let refreshing = Task { [authRecovery] in await authRecovery.refreshManagedAccount() }
                var refresh = await valueUnlessCancelled(duringStartupOf: session) { await refreshing.value }
                if refresh == nil, failedCandidateIsCurrent() {
                    refresh = await refreshing.value
                }
                // The refresh suspends; a controller or attempt installed meanwhile is not this
                // start's to reconnect or retire.
                guard let refresh, failedCandidateIsCurrent() else { return .superseded }
                switch refresh {
                case let .requiresUserLogin(guidance):
                    _ = markCodexReconnectNeeded(for: session, source: "managed-auth-recovery-required-during-start")
                    signInGuidance = AIProviderError.invalidConfiguration(detail: guidance)
                case let .executableUnavailable(message):
                    signInGuidance = AIProviderError.invalidConfiguration(detail: message)
                case .recovered:
                    _ = invalidateCodexControllerForReconnect(
                        session: session,
                        expectedController: failedCandidateController,
                        source: "managed-auth-recovery-during-start",
                        preserveRunID: true
                    )
                    let recoveredController: any CodexSessionControlling
                    switch await prepareCodexController() {
                    case let .prepared(controller):
                        recoveredController = controller
                    case let .stopped(stop):
                        // Controller preparation can abandon after its retirement await when the
                        // run or attempt moved on. That is stale recovery, not an auth failure.
                        return stop.readinessOutcome
                    }
                    failedCandidateController = recoveredController
                    failedCandidateControllerGeneration = session.codexControllerGeneration
                    do {
                        return try await startCandidate(recoveredController, generation: failedCandidateControllerGeneration)
                    } catch {
                        if let ended = await endJoinedRunIfCodexProcessExited(
                            joinedRun,
                            in: session,
                            on: recoveredController,
                            startError: error
                        ) {
                            return ended
                        }
                        controllerError = error
                    }
                }
            }
            // Auth recovery suspends and may have started a recovered controller of its own.
            guard failedCandidateIsCurrent() else { return .superseded }
            // Both starts in this block can end in the fresh attempt, whose failure is a failed
            // start whichever request failed.
            let freshStartFailure = controllerError as? CodexFreshStartFallbackFailure
            if let freshStartFailure {
                controllerError = freshStartFailure.underlyingError
            }
            let attemptedResume = freshStartFailure == nil && Self.isCodexResumeAttempt(existingRef)
            // A timeout doesn't show that the saved conversation is gone. The conversation stays the
            // next start's resume target, and the count only chooses the message.
            let resumeTimeoutCount: Int? = {
                guard attemptedResume, signInGuidance == nil, let existingRef else { return nil }
                return recordCodexResumeTimeoutIfNeeded(
                    session: session,
                    existingRef: existingRef,
                    error: controllerError
                )
            }()
            if resumeTimeoutCount == nil {
                resetCodexResumeTimeoutState(for: session)
            }
            retireOrMarkFailedStartup(
                error: controllerError,
                candidate: failedCandidateController,
                timeoutSource: attemptedResume ? "resume-timeout" : "start-timeout"
            )
            let reportedError = signInGuidance ?? controllerError
            if reportedError is CancellationError {
                return .cancelled
            }
            if let resumeTimeoutCount {
                return .failed(.resumeTimeout(controllerError, consecutiveTimeouts: resumeTimeoutCount))
            }
            return .failed(.nativeSession(reportedError, attemptedResume: attemptedResume))
        }
    }

    static let managedSessionFencedStartupFailure = CodexStartupFailure(
        phase: .preparation,
        message: CodexManagedSessionFence.blockedMessage,
        failureReason: .agentError
    )

    /// The exit has already ended the run that the startup joined.
    private static let processExitedStartupFailure = CodexStartupFailure(
        phase: .nativeStart,
        message: codexProcessEndedMessage,
        failureReason: .processCrash,
        isSettled: true
    )

    /// Whether a start shows that Codex's process ended. The other transport errors don't by
    /// themselves: they also follow a planned shutdown, and a process that never ran. A start without
    /// an error has only its closed connection to show it.
    private static func startShowsCodexProcessExit(on controller: any CodexSessionControlling, error: Error?) -> Bool {
        if let error {
            let cause = (error as? CodexFreshStartFallbackFailure)?.underlyingError ?? error
            if case CodexAppServerClient.ClientError.processExited = cause {
                return true
            }
        }
        return controller.hasObservedUnexpectedTransportEnd
    }

    /// Whether `run` has ended because Codex's process exited, which its error already reports.
    private func runWasEndedByCodexProcessExit(_ run: AgentRunOwnership?, in session: AgentTabSession) -> Bool {
        guard let run, let revision = session.lastTerminalCommitRevision else { return false }
        return revision.ownership == run && revision.failureReason == .processCrash
    }

    /// Ends the run whose Codex process exited, with one error. The event stream and a failed request
    /// can both report the exit, in either order. The first retires the controller, and the second finds
    /// it gone and gets false.
    @discardableResult
    private func endRunOfExitedCodexProcess(
        _ session: AgentTabSession,
        ownership: AgentRunOwnership,
        controller: any CodexSessionControlling,
        cancelEventTask: Bool = true
    ) async -> Bool {
        guard session.activeRunOwnership == ownership,
              let installed = session.codexController,
              Self.sameCodexControllerInstance(installed, controller)
        else { return false }
        // The error would count as the reply to an unsent message above it, so those go back first. Retiring
        // the controller then returns the queue, which is older and belongs above them in the message box.
        let gate = session.codexDispatchSerialGate
        let stoppedTicket = gate.stopWaitingSubmissions(excluding: session.unresolvedStartupTicket, reason: .processExited)
        let runID = session.runID
        invalidateCodexControllerForReconnect(
            session: session,
            expectedController: controller,
            source: "unexpected-stream-end",
            cancelEventTask: cancelEventTask,
            preserveRunID: true
        )
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "unexpected-stream-end",
            errorMessage: Self.codexProcessEndedMessage,
            failureReason: .processCrash,
            deleteDeferredFilesWhenFailureHasNoInFlight: true,
            expectedOwnership: ownership
        )
        if let stoppedTicket {
            gate.reportStoppedSteers(after: stoppedTicket)
        }
        // A startup that goes on waiting for a sign-in, or for this process to route, would hold its claim
        // and turn the next message away.
        codexStartupClaimsByTabID[session.tabID]?.leaveWait?()
        if let runID {
            await MCPRoutingWaiter.notifyFailed(runID: runID)
        }
        return true
    }

    /// An exited process can have written anything last, so a joined run ends before its start's error
    /// is read as a missing thread or an expired sign-in.
    private func endJoinedRunIfCodexProcessExited(
        _ joinedRun: AgentRunOwnership?,
        in session: AgentTabSession,
        on controller: any CodexSessionControlling,
        startError: Error?
    ) async -> CodexNativeReadinessOutcome? {
        guard let joinedRun, Self.startShowsCodexProcessExit(on: controller, error: startError),
              await endRunOfExitedCodexProcess(session, ownership: joinedRun, controller: controller)
        else { return nil }
        return .failed(Self.processExitedStartupFailure)
    }

    /// The outcome for a startup path that finished without an error. A usable controller must
    /// report an active thread; one that does not is a thread-identity failure rather than a
    /// silent return the send path would later misreport. A connection that has closed still has its
    /// thread, and the event reader can be a moment behind, so a joined run ends here.
    private func codexReadinessOutcomeAfterStartup(
        session: AgentTabSession,
        runAttemptID: UUID?,
        joinedRun: AgentRunOwnership?
    ) async -> CodexNativeReadinessOutcome {
        // Startup suspends, and the run it began under can end and a successor take the session;
        // the controller installed now belongs to whichever attempt is current.
        guard session.activeRunAttemptID == runAttemptID else { return .superseded }
        guard let controller = session.codexController else {
            return .failed(CodexStartupFailure(
                phase: .nativeStart,
                message: "Codex startup failed: no native session controller was available after startup.",
                failureReason: .agentError
            ))
        }
        if let ended = await endJoinedRunIfCodexProcessExited(joinedRun, in: session, on: controller, startError: nil) {
            return ended
        }
        guard controller.hasActiveThread else {
            return .failed(CodexStartupFailure(
                phase: .threadIdentity,
                message: "Codex startup failed: the native session did not report an active thread after startup.",
                failureReason: .agentError
            ))
        }
        return .ready(.init(
            controller: controller,
            controllerGeneration: session.codexControllerGeneration,
            processRunID: session.runID,
            threadID: controller.currentSessionReference?.conversationID,
            runAttemptID: runAttemptID
        ))
    }

    /// Settles a new initial attempt whose startup failed before native setup began, such as the
    /// runner's own readiness check. Only the exact attempt the caller owns is settled, so a late
    /// failure cannot land on a successor.
    func failCodexStartupBeforeNativeSetup(
        _ failure: CodexStartupFailure,
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?
    ) async {
        await commitStartupFailure(
            failure,
            session: session,
            ownership: ownership,
            attachmentReservationID: attachmentReservationID
        )
    }

    /// Settles the attempt `ownership` names as failed with the startup's own cause. A failure
    /// its failing path already settled, or an attempt a successor has replaced, is left alone.
    private func commitStartupFailure(
        _ failure: CodexStartupFailure,
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        attachmentReservationID: UUID?
    ) async {
        guard !failure.isSettled, session.activeRunOwnership == ownership else { return }
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "startup-\(failure.phase.rawValue)",
            errorMessage: failure.message,
            failureReason: failure.failureReason,
            notifyOnCompleted: false,
            attachmentReservationID: attachmentReservationID,
            expectedOwnership: ownership
        )
    }

    /// Rejects a send whose native session could not be made ready. A new initial attempt settles
    /// as failed with the startup's own cause; a submission into an already active run only
    /// reports the rejection and leaves that run alone.
    private func rejectCodexStartup(
        _ failure: CodexStartupFailure,
        session: AgentTabSession,
        ownership: AgentRunOwnership?,
        attachmentReservationID: UUID?,
        terminalizeRejectedSend: Bool
    ) async -> NativeSendOutcome {
        logCodex("[AgentModeVM] sendCodexNativeMessage: startup failed phase=\(failure.phase.rawValue) settled=\(failure.isSettled)")
        // The failing path already settled and reported this attempt, and its settlement can
        // suspend long enough for a successor to own the session; nothing here is ours to change.
        guard !failure.isSettled else { return .failed(message: failure.message) }
        // Every step below acts on the attempt this send started under; a successor that took
        // the session meanwhile keeps its own recovery state, attachments, and result.
        guard session.activeRunOwnership == ownership else { return .failed(message: failure.message) }
        markCodexReconnectNeeded(for: session, source: "send-startup-\(failure.phase.rawValue)")
        clearCodexPendingAuthRetryTurn(session)
        if terminalizeRejectedSend {
            // A send with no attempt of its own has nothing to settle.
            if let ownership {
                await commitStartupFailure(
                    failure,
                    session: session,
                    ownership: ownership,
                    attachmentReservationID: attachmentReservationID
                )
            }
        } else {
            session.appendItem(AgentChatItem.error(failure.message, sequenceIndex: session.nextSequenceIndex))
            setRunningStatus(nil, source: nil, session: session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.scheduleSave(for: session.tabID)
        }
        return terminalizeRejectedSend ? .failed(message: failure.message) : .preDispatchRejected(message: failure.message)
    }

    private enum CodexTurnDispatchPlan {
        case start
        case steer(AgentTabSession.CodexAuthoritativeTurnIdentity)
        case fallback(CodexTurnFallbackDecision)
    }

    private func codexTurnDispatchPlan(
        wasRunAlreadyActive: Bool,
        session: AgentTabSession
    ) -> CodexTurnDispatchPlan {
        guard wasRunAlreadyActive else { return .start }
        guard let identity = session.codexAuthoritativeActiveTurn else {
            if let anonymous = session.codexAnonymousActiveTurn {
                return .fallback(.nonSteerableTurn(kind: anonymous.turnKind))
            }
            return .fallback(.activeWithoutAuthoritativeIdentity)
        }
        guard authoritativeCodexTurnIsCurrent(identity, session: session) else {
            return .fallback(.staleAuthoritativeIdentity)
        }
        if session.codexPendingSteerLifecycleReconciliation?.priorIdentity == identity {
            return .fallback(.staleAuthoritativeIdentity)
        }
        guard identity.turnKind == .user else {
            return .fallback(.nonSteerableTurn(kind: identity.turnKind))
        }
        return .steer(identity)
    }

    private static let startupInProgressSendMessage =
        "Codex did not send because thread routing is still being confirmed."

    private static let signInRefreshSendMessage =
        "Codex did not send because its sign-in is being refreshed. Send it again in a moment."

    /// The outcome of a send turned away because another startup holds the tab's startup claim. A
    /// submission into an active run is only rejected. A new initial attempt fails, and its runner
    /// commits that failure. `finalizeCodexRun` isn't used, because it also resets the tab-wide
    /// Codex state the other startup is using and can retire that startup's controller.
    private func startupInProgressSendOutcome(
        for session: AgentTabSession,
        terminalizeRejectedSend: Bool
    ) -> NativeSendOutcome {
        guard terminalizeRejectedSend else {
            return .preDispatchRejected(message: Self.startupInProgressSendMessage)
        }
        // The terminal commit requires drained buffers, and a finished turn's background command
        // can still have output waiting in one.
        flushCommandExecutionRunningUpdates(session: session)
        return .failed(message: Self.startupInProgressSendMessage)
    }

    private static let managedAuthReplayBlockedByStartupMessage =
        "Codex authentication was refreshed, but the message was not resent because another Codex startup was still confirming thread routing. Send it again."

    private static let managedAuthReplaySupersededMessage =
        "Codex authentication was refreshed, but the chat changed before the message was resent. Send it again."

    @discardableResult
    func sendCodexNativeMessage(
        session: AgentTabSession,
        text: String,
        attachments: [AgentImageAttachment],
        fallbackContext: AgentTabSession.CodexFallbackSubmissionContext? = nil,
        attachmentReservationID: UUID? = nil,
        policyAlreadyInstalled: Bool = false,
        terminalizeRejectedSend: Bool = true
    ) async -> NativeSendOutcome {
        logCodex("[AgentModeVM] sendCodexNativeMessage called for tab \(session.tabID)")
        // Another startup has not published its thread yet, or a sign-in recovery still has to send the
        // run's message again. This send changes nothing, and the user resends once that settles.
        func outcomeWhileCodexIsBusy() -> NativeSendOutcome? {
            if hasCodexStartupClaim(for: session) {
                return startupInProgressSendOutcome(for: session, terminalizeRejectedSend: terminalizeRejectedSend)
            }
            if let recovery = codexSignInRecoveriesByTabID[session.tabID], recovery.ownership == session.activeRunOwnership {
                return .preDispatchRejected(message: Self.signInRefreshSendMessage)
            }
            return nil
        }
        if let outcome = outcomeWhileCodexIsBusy() {
            return outcome
        }
        let wasRunAlreadyActive = session.runState.isActive
        let runAttemptIDAtSendEntry = session.activeRunAttemptID
        let ownershipAtSendEntry = session.activeRunOwnership
        let activeSendRunID = wasRunAlreadyActive ? session.runID : nil
        let turn = session.codexDispatchTargetTurnID
        let generation = session.codexControllerGeneration
        let thread = session.codexConversationID
        let delivery = fallbackContext?.delivery
        let control = session.mcpControlContext

        func ownsAttempt() -> Bool {
            session.activeRunAttemptID == runAttemptIDAtSendEntry
                && delivery?.matches(session) != false && delivery?.state != .returned
                && ownershipAtSendEntry.map { session.isCurrentRunAttemptForCurrentBinding($0) } != false
        }

        func ownsActiveTurn() -> Bool {
            ownsAttempt() && session.runState.isActive && session.runID == activeSendRunID
                && session.matchesCodexDispatchTarget(generation: generation, threadID: thread, turnID: turn)
        }

        let shouldDrainActiveAgentRunWaits = fallbackContext?.origin.isMCP != true
        if let activeSendRunID, shouldDrainActiveAgentRunWaits {
            let normalizedDraftText = fallbackContext?.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
            let steeringMessage = normalizedDraftText?.isEmpty == false ? normalizedDraftText : nil
            let drained = await activeAgentRunWaitDrain(
                activeSendRunID,
                runAttemptIDAtSendEntry,
                "codex-native-active-send",
                steeringMessage
            )
            if Task.isCancelled {
                return .cancelled
            }
            guard ownsActiveTurn() else {
                return .preDispatchRejected(message: "The Codex run changed before dispatch.")
            }
            guard drained else {
                let message = "Codex did not send because child agent_run.wait scopes did not drain after steering wake."
                logCodex("[AgentModeVM] sendCodexNativeMessage: \(message)")
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                viewModel?.scheduleSave(for: session.tabID)
                return .preDispatchRejected(message: message)
            }
        }
        if let outcome = outcomeWhileCodexIsBusy() {
            return outcome
        }
        let hadResumeEligibleCodexHistoryBeforeSend = Self.hasResumeEligibleCodexHistory(
            session.items,
            besides: fallbackContext?.optimisticUserItemID
        )
        session.waitingPrompt = nil
        clearCodexNativeToolLiveness(session)
        setRunningStatus("Initializing…", source: .transport, session: session, urgent: true)
        session.runState = .running
        let sendStartedAt = Date()
        session.codexLastEventAt = sendStartedAt
        recordCodexWatchdogProgress(for: session, at: sendStartedAt)
        viewModel?.setAgentRunActive(session.tabID, isActive: true)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        cancelCodexIdleShutdown(for: session.tabID)

        let selection = effectiveCodexSelection(for: session)
        let signInRetry = CodexSignInRetry()
        session.codexPendingAuthRetryTurn = .init(
            text: text,
            images: attachments,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
            serviceTier: selection.serviceTier,
            attachmentReservationID: attachmentReservationID,
            delivery: delivery,
            expectedTurnID: wasRunAlreadyActive
                ? session.codexAuthoritativeActiveTurn?.turnID
                : nil,
            retry: signInRetry
        )
        func clearInstalledRetry() {
            if session.codexPendingAuthRetryTurn?.retry === signInRetry {
                session.codexPendingAuthRetryTurn = nil
            }
        }

        let readiness = await ensureCodexNativeSession(
            session: session,
            policyAlreadyInstalled: policyAlreadyInstalled,
            deferReconnectForCurrentActiveTurn: wasRunAlreadyActive,
            skipResumeWhenNoPriorCodexHistory: !wasRunAlreadyActive && !hadResumeEligibleCodexHistoryBeforeSend,
            joinedRun: wasRunAlreadyActive ? ownershipAtSendEntry : nil
        )
        if Task.isCancelled || {
            if case .cancelled = readiness {
                true
            } else {
                false
            }
        }() {
            // The run was cancelled during startup — e.g. while the MCP routing wait was suspended. The
            // controller may still report an active thread before the run's cancellation machinery
            // invalidates it, so re-check cancellation here rather than trusting the controller guard,
            // and unwind without dispatching a first turn. Cancellation owns the terminal state, so this
            // publishes no failure.
            return .cancelled
        }
        if case let .failed(failure) = readiness, failure.isSettled {
            return .failed(message: failure.message)
        }
        guard ownsAttempt(), !wasRunAlreadyActive || ownsActiveTurn() else {
            clearInstalledRetry()
            return .stale(reason: "The run changed before the native session was ready.")
        }
        let controller: any CodexSessionControlling
        switch readiness {
        case let .ready(ready):
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, ready.controller),
                  ready.controllerGeneration == session.codexControllerGeneration,
                  ready.processRunID == session.runID,
                  activeController.hasActiveThread
            else {
                // Readiness is reported by the path that just installed the controller, so losing
                // it before this synchronous check is a coordinator invariant violation.
                return await rejectCodexStartup(
                    CodexStartupFailure(
                        phase: .threadIdentity,
                        message: "Codex startup failed: the native session reported ready but its controller was replaced or no longer has an active thread.",
                        failureReason: .agentError
                    ),
                    session: session,
                    ownership: ownershipAtSendEntry,
                    attachmentReservationID: attachmentReservationID,
                    terminalizeRejectedSend: terminalizeRejectedSend
                )
            }
            controller = activeController
        case let .failed(failure):
            return await rejectCodexStartup(
                failure,
                session: session,
                ownership: ownershipAtSendEntry,
                attachmentReservationID: attachmentReservationID,
                terminalizeRejectedSend: terminalizeRejectedSend
            )
        case .superseded:
            // A start that still owns its attempt has nobody else to settle it; otherwise the
            // superseded work leaves the successor alone.
            let stillOwnsAttempt = runAttemptIDAtSendEntry != nil
                && runAttemptIDAtSendEntry == session.activeRunAttemptID
                && session.runState.isActive
            guard stillOwnsAttempt, session.selectedAgent == .codexExec else {
                clearInstalledRetry()
                return .stale(reason: "Codex startup was superseded before the native session was ready.")
            }
            return await rejectCodexStartup(
                CodexStartupFailure(
                    phase: .preparation,
                    message: "Codex startup failed: the session changed before the native session was ready.",
                    failureReason: .agentError
                ),
                session: session,
                ownership: ownershipAtSendEntry,
                attachmentReservationID: attachmentReservationID,
                terminalizeRejectedSend: terminalizeRejectedSend
            )
        case .startupInProgress:
            clearInstalledRetry()
            return startupInProgressSendOutcome(for: session, terminalizeRejectedSend: terminalizeRejectedSend)
        case .cancelled:
            preconditionFailure("Cancelled readiness returns before controller selection")
        }

        guard let sendRunID = session.runID else {
            clearCodexPendingAuthRetryTurn(session)
            let message = "Codex native send failed: run not ready"
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: "send-no-run",
                    errorMessage: message,
                    notifyOnCompleted: false
                )
            } else {
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                setRunningStatus(nil, source: nil, session: session)
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                viewModel?.scheduleSave(for: session.tabID)
            }
            return .failed(message: message)
        }

        let readyGeneration = session.codexControllerGeneration
        func current() -> Bool {
            ownsAttempt() && session.runID == sendRunID && session.runState.isActive
                && session.codexControllerGeneration == readyGeneration
                && (!wasRunAlreadyActive || session.codexConversationID == thread)
        }

        func accepted(_ state: CodexSteerAckTracker.TerminalState) {
            delivery?.state = .accepted
            if case let .mcp(attemptID) = fallbackContext?.origin {
                session.codexSteerAckTracker.resolve(attemptID: attemptID, state: state)
            }
        }

        let dispatchPlan = codexTurnDispatchPlan(
            wasRunAlreadyActive: wasRunAlreadyActive,
            session: session
        )
        if case let .fallback(decision) = dispatchPlan {
            clearCodexPendingAuthRetryTurn(session)
            return enqueueCodexFallback(
                session: session,
                context: fallbackContext,
                text: text,
                images: attachments,
                selection: selection,
                attachmentReservationID: attachmentReservationID,
                reason: decision,
                controller: controller
            )
        }

        var startMayHaveArrived = false
        var unansweredStart: CodexUnansweredStart?
        // What a sign-in recovery or the watchdog decided for a start whose request returned late.
        func lateOutcome() async -> NativeSendOutcome? {
            // A message that Codex refused isn't in the thread, so no turn there decides what became of it.
            if startMayHaveArrived, let decision = await codexStartDecision(for: unansweredStart, session: session) {
                return startDecisionOutcome(decision)
            }
            // The event task or the watchdog can have started a recovery that sends the message again.
            if let recovery = signInRetry.recovery {
                return await signInRecoveryOutcome(recovery.value)
            }
            return nil
        }
        func signInRecoveryOutcome(_ end: CodexSignInRecoveryEnd) -> NativeSendOutcome {
            switch end {
            case .resent:
                accepted(.startAccepted)
                return .sent
            case .cancelled:
                return .cancelled
            case .notOurs where delivery?.state == .unsent && !(ownsAttempt() && session.runState.isActive):
                return .preDispatchRejected(message: "Codex send was cancelled before provider dispatch.")
            case .failed, .notOurs:
                return .failed(message: "Codex native send failed after managed authentication recovery.")
            }
        }
        func startDecisionOutcome(_ decision: CodexStartDecision) -> NativeSendOutcome {
            switch decision {
            case .accepted:
                accepted(.startAccepted)
                return .sent
            case .cancelled:
                return .cancelled
            case .failed:
                return .failed(message: recoveryFailureMessage())
            case .superseded:
                return .stale(reason: "The Codex run changed during dispatch.")
            }
        }
        do {
            setRunningStatus("Sending message…", source: .transport, session: session, urgent: true)
            switch dispatchPlan {
            case .start:
                let hookGateDispatchOwnerToken = try await gateFirstTurnForCodexHooks(
                    session: session,
                    controller: controller
                )
                var dispatched = false
                do {
                    defer {
                        if let hookGateDispatchOwnerToken {
                            session.finishCodexHookGateOwnerDispatch(
                                token: hookGateDispatchOwnerToken,
                                succeeded: dispatched
                            )
                        }
                    }
                    guard current(), !Task.isCancelled else { throw CancellationError() }
                    beginTrackedCodexUserTurn(session)
                    updateCodexStallWatchdogState(for: session)
                    try await startCodexHookGateOwnerTurn(
                        ownerToken: hookGateDispatchOwnerToken,
                        controller: controller,
                        session: session
                    ) {
                        detachCodexFallbackAttachmentReservation(attachmentReservationID, session: session)
                        startMayHaveArrived = true
                        delivery?.state = .uncertain
                        unansweredStart = CodexUnansweredStart(session, signInRetry: signInRetry)
                        codexUnansweredStarts[ObjectIdentifier(controller)] = unansweredStart
                        defer { forgetUnansweredCodexStart(unansweredStart, controller: controller) }
                        return try await controller.startUserTurn(
                            text: text,
                            images: attachments,
                            model: selection.model,
                            reasoningEffort: selection.reasoningEffort,
                            serviceTier: selection.serviceTier
                        )
                    }
                    dispatched = true
                }
                // Once the connection was replaced or the run ended, the reply no longer decides.
                if !current(), let outcome = await lateOutcome() {
                    return outcome
                }
                accepted(.startAccepted)
            case let .steer(identity):
                guard ownsActiveTurn(), !Task.isCancelled else { throw CancellationError() }
                session.codexPendingAuthRetryTurn?.expectedTurnID = identity.turnID
                detachCodexFallbackAttachmentReservation(attachmentReservationID, session: session)
                delivery?.state = .uncertain
                let receipt: CodexTurnSteerReceipt
                var retryTurnID: String?
                do {
                    receipt = try await controller.steerUserTurn(
                        text: text,
                        images: attachments,
                        expectedTurnID: identity.turnID
                    )
                } catch let mismatch as CodexTurnSteerError {
                    guard case let .expectedTurnMismatch(expectedTurnID, actualTurnID, _) = mismatch,
                          expectedTurnID == identity.turnID,
                          let actualTurnID = actualTurnID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !actualTurnID.isEmpty, actualTurnID != expectedTurnID,
                          current(), session.codexAuthoritativeActiveTurn == identity, !Task.isCancelled
                    else {
                        throw mismatch
                    }
                    retryTurnID = actualTurnID
                    let reconciliation = AgentTabSession.CodexPendingSteerLifecycleReconciliation(
                        priorIdentity: identity,
                        acceptedDispatchTurnID: actualTurnID
                    )
                    session.codexPendingSteerLifecycleReconciliation = reconciliation
                    defer {
                        if current(), session.codexPendingSteerLifecycleReconciliation == reconciliation {
                            session.codexPendingSteerLifecycleReconciliation = nil
                        }
                    }
                    receipt = try await controller.steerUserTurn(
                        text: text,
                        images: attachments,
                        expectedTurnID: actualTurnID
                    )
                }
                accepted(.steerAccepted)
                guard current() else { return .sent }
                await reconcileAcceptedCodexSteerMismatch(
                    from: identity,
                    retryTurnID: retryTurnID,
                    acceptedTurnID: receipt.acceptedTurnID,
                    controller: controller,
                    session: session
                )
            case .fallback:
                preconditionFailure("Fallback dispatch plans return before provider dispatch")
            }
            guard current() else { return .sent }
            await applySuccessfulCodexNativeSend(
                for: session,
                attachments: attachments,
                attachmentReservationID: attachmentReservationID
            )
            if fallbackContext?.origin == .manual, let control, current(), session.mcpControlContext == control {
                await viewModel?.signalCodexInstructionDelivered(for: session)
            }
            return .sent
        } catch let steerError as CodexTurnSteerError {
            delivery?.state = .unsent
            guard current(), !Task.isCancelled else {
                return .preDispatchRejected(message: "Codex refused the message after the run changed.")
            }
            session.codexPendingTurnKind = nil
            let decision: CodexTurnFallbackDecision = switch steerError {
            case let .noActiveTurn(failure):
                .noActiveTurn(failure: failure)
            case let .expectedTurnMismatch(expectedTurnID, actualTurnID, failure):
                .expectedTurnMismatch(
                    expectedTurnID: expectedTurnID,
                    actualTurnID: actualTurnID,
                    failure: failure
                )
            case let .activeTurnNotSteerable(turnKind, failure):
                .activeTurnNotSteerable(turnKind: turnKind, failure: failure)
            }
            clearCodexPendingAuthRetryTurn(session)
            return enqueueCodexFallback(
                session: session,
                context: fallbackContext,
                text: text,
                images: attachments,
                selection: selection,
                attachmentReservationID: attachmentReservationID,
                reason: decision,
                controller: controller
            )
        } catch {
            // The controller changes before a recovery that the event task started sends the message again.
            if !wasRunAlreadyActive, session.codexController === controller, CodexAppServerClient.isRefusal(error) {
                startMayHaveArrived = false
                delivery?.state = .unsent
            }
            // The event task can have reported the same failure first.
            if !wasRunAlreadyActive, let outcome = await lateOutcome() {
                return outcome
            }
            guard current() else {
                if let delivery, delivery.state == .unsent, delivery.matches(session) {
                    return .preDispatchRejected(message: "Codex send was cancelled before provider dispatch.")
                }
                return .stale(reason: "The Codex run changed during dispatch.")
            }
            if error is CancellationError {
                session.codexPendingTurnKind = nil
                clearCodexPendingAuthRetryTurn(session)
                if terminalizeRejectedSend {
                    await finalizeCodexRun(
                        session,
                        turnStatus: .interrupted,
                        reason: "send-cancelled",
                        notifyOnCompleted: false
                    )
                } else {
                    setRunningStatus(nil, source: nil, session: session)
                    viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                }
                return .cancelled
            }
            session.codexPendingTurnKind = nil
            logCodex("[AgentModeVM] sendCodexNativeMessage: error - \(error)")
            // Codex can have acted on a message that it didn't refuse, so that one isn't sent again. The
            // error of a process that exited doesn't tell whether the message went out, and it can quote a
            // sign-in failure from the process's output.
            if !wasRunAlreadyActive, !startMayHaveArrived, let end = await recoverCodexSignIn(
                for: session,
                issue: nil,
                message: error.localizedDescription,
                sourceController: controller
            ) {
                return signInRecoveryOutcome(end)
            }
            markCodexReconnectNeeded(for: session, source: "send-error")
            clearCodexPendingAuthRetryTurn(session)
            let message = "Codex native send failed: \(error.localizedDescription)"
            if terminalizeRejectedSend {
                await finalizeCodexRun(
                    session,
                    turnStatus: .failed,
                    reason: "send-error",
                    errorMessage: message,
                    notifyOnCompleted: false
                )
            } else {
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
                setRunningStatus(nil, source: nil, session: session)
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                viewModel?.scheduleSave(for: session.tabID)
            }
            return .failed(message: message)
        }
    }

    private func ensureCodexToolTrackingForReadySessionIfNeeded(for session: AgentTabSession, runID: UUID) async {
        guard shouldManageCodexTooling, session.selectedAgent == .codexExec, session.runID == runID, session.codexController?.hasActiveThread == true else { return }
        await ensureCodexToolTrackingIfNeeded(for: session, runID: runID)
    }

    func ensureCodexToolTrackingIfNeeded(for session: AgentTabSession, runID: UUID) async {
        guard shouldManageCodexTooling else { return }
        let controller = toolTrackingByTabID[session.tabID] ?? {
            let c = AgentToolTrackingController()
            toolTrackingByTabID[session.tabID] = c
            return c
        }()
        await controller.startTracking(
            runID: runID,
            clientNameHint: AgentProviderKind.codexExec.mcpClientNameHint,
            onCalled: { [weak self, weak session] invocationID, toolName, args in
                guard let self, let session else { return }
                handleCodexToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
            },
            onCompleted: { [weak self, weak session] invocationID, toolName, args, resultJSON, isError in
                guard let self, let session else { return }
                handleCodexToolResult(invocationID: invocationID, toolName: toolName, args: args, resultJSON: resultJSON, isError: isError, session: session)
            }
        )
    }

    private func handleCodexToolCall(
        invocationID: UUID?,
        toolName: String,
        args: [String: Value]?,
        session: AgentTabSession
    ) {
        guard isRepoPromptTrackerToolName(toolName) else { return }
        logCodexTranscriptOrdering(
            "tracker toolCall received",
            session: session,
            extra: "tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil")"
        )
        recordCodexWatchdogProgress(for: session)
        updateCodexStallWatchdogState(for: session)
        sealAssistantBoundary(session)
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        let argsJSON = Self.encodeArgsToJSON(args)
        let toolItem = AgentChatItem.toolCall(
            name: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            sequenceIndex: session.nextSequenceIndex
        )
        session.appendItem(toolItem)
        viewModel?.requestUIRefresh(tabID: session.tabID)
    }

    private func handleCodexToolResult(
        invocationID: UUID?,
        toolName: String,
        args: [String: Value]?,
        resultJSON: String,
        isError: Bool,
        session: AgentTabSession
    ) {
        guard isRepoPromptTrackerToolName(toolName) else { return }
        logCodexTranscriptOrdering(
            "tracker toolResult received",
            session: session,
            extra: "tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError)"
        )
        recordCodexWatchdogProgress(for: session)
        updateCodexStallWatchdogState(for: session)
        sealAssistantBoundary(session)
        guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
        let argsJSON = Self.encodeArgsToJSON(args)
        let canonicalToolName = MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
        var correlationPath = "none"
        var inspectedItemCount = 0
        let matchingIndex: Int? = {
            func namesMatch(_ candidate: String?) -> Bool {
                (MCPIntegrationHelper.canonicalRepoPromptToolName(candidate) ?? candidate) == canonicalToolName
            }
            if let invocationID {
                let indexedCandidates = session.indexedToolItemIndices(invocationID: invocationID)
                inspectedItemCount += indexedCandidates.count
                if let indexedMatch = indexedCandidates.last(where: { namesMatch(session.items[$0].toolName) }) {
                    correlationPath = "invocation_id"
                    return indexedMatch
                }
                let fallback = session.activeTurnToolItemIndices(where: {
                    $0.toolInvocationID == invocationID && namesMatch($0.toolName)
                })
                inspectedItemCount += fallback.scannedItemCount
                correlationPath = fallback.lastIndex == nil ? "none" : "invocation_id_active_turn_scan"
                return fallback.lastIndex
            }
            let fallbackSignature = AgentTabSession.canonicalToolInvocationSignature(
                toolName: canonicalToolName,
                argsJSON: argsJSON
            )
            let signatureCandidates = session.indexedToolItemIndices(signature: fallbackSignature)
            inspectedItemCount += signatureCandidates.count
            if let argsMatchedIndex = signatureCandidates.last(where: {
                session.items[$0].toolInvocationID == nil && namesMatch(session.items[$0].toolName)
            }) {
                correlationPath = "signature"
                return argsMatchedIndex
            }
            let signatureFallback = session.activeTurnToolItemIndices(where: {
                $0.toolInvocationID == nil
                    && namesMatch($0.toolName)
                    && AgentTabSession.canonicalToolInvocationSignature(
                        toolName: $0.toolName,
                        argsJSON: $0.toolArgsJSON
                    ) == fallbackSignature
            })
            inspectedItemCount += signatureFallback.scannedItemCount
            if let argsMatchedIndex = signatureFallback.lastIndex {
                correlationPath = "signature_active_turn_scan"
                return argsMatchedIndex
            }
            let normalizedToolName = AgentTabSession.normalizedToolCorrelationName(canonicalToolName)
            let nameCandidates = session.indexedNilInvocationToolItemIndices(
                normalizedToolName: normalizedToolName
            )
            inspectedItemCount += nameCandidates.count
            if let nameMatchedIndex = nameCandidates.last(where: { namesMatch(session.items[$0].toolName) }) {
                correlationPath = "name_fallback"
                return nameMatchedIndex
            }
            let nameFallback = session.activeTurnToolItemIndices(where: {
                $0.toolInvocationID == nil && namesMatch($0.toolName)
            })
            inspectedItemCount += nameFallback.scannedItemCount
            correlationPath = nameFallback.lastIndex == nil ? "none" : "name_active_turn_scan"
            return nameFallback.lastIndex
        }()
        MCPToolObserverAttributionContext.record(
            correlationPath: correlationPath,
            scannedItemCount: inspectedItemCount
        )
        if let index = matchingIndex {
            // Prevent apply_patch terminal → running regression.
            if Self.shouldIgnoreApplyPatchRunningRegression(
                existingResultJSON: session.items[index].toolResultJSON,
                incomingResultJSON: resultJSON,
                toolName: toolName
            ) {
                return
            }
            var updated = session.items[index]
            updated.kind = .toolResult
            updated.toolResultJSON = resultJSON
            updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
            updated.toolIsError = isError
            updated.text = resultJSON
            session.replaceItem(at: index, with: updated)
        } else {
            let toolResultItem = AgentChatItem.toolResult(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: resultJSON,
                isError: isError,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolResultItem)
        }
        reconcileCodexCommandExecutionRunningUpdate(
            toolName: toolName,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            isError: isError,
            session: session
        )
        viewModel?.requestUIRefresh(tabID: session.tabID)
    }

    /// Returns `true` when an incoming apply_patch running payload should be ignored
    /// because the existing transcript item already holds a terminal result.
    private static func shouldIgnoreApplyPatchRunningRegression(
        existingResultJSON: String?,
        incomingResultJSON: String,
        toolName: String
    ) -> Bool {
        let normalized = Self.normalizedExternalToolName(toolName)
        guard normalized == "apply_patch", CodexNativeSessionController.applyPatchResultIndicatesTerminal(raw: existingResultJSON) else {
            return false
        }
        return CodexNativeSessionController.applyPatchResultIndicatesRunning(raw: incomingResultJSON)
    }

    private static func encodeArgsToJSON(_ args: [String: Value]?) -> String? {
        guard let args, !args.isEmpty else { return nil }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(args)
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func enqueueAssistantDelta(
        _ delta: String,
        scope explicitScope: CodexNativeSessionController.ItemScope? = nil,
        session: AgentTabSession
    ) {
        let effectiveScope = explicitScope ?? session.pendingCodexAssistantScope
        if let pendingScope = session.pendingCodexAssistantScope,
           let effectiveScope,
           pendingScope != effectiveScope
        {
            sealAssistantBoundary(session)
        } else if explicitScope != nil,
                  session.pendingCodexAssistantScope == nil,
                  !session.pendingAssistantDelta.isEmpty
                  || session.items.last.map({ $0.kind == .assistant && $0.isStreaming }) == true
        {
            sealAssistantBoundary(session)
        }
        if let effectiveScope {
            session.pendingCodexAssistantScope = effectiveScope
        }
        let existingAssistantText: String = {
            if let effectiveScope,
               let rowID = session.codexAssistantRowIDByScope[effectiveScope],
               let row = session.items.first(where: { $0.id == rowID })
            {
                return row.text
            }
            guard let lastItem = session.items.last, lastItem.kind == .assistant, lastItem.isStreaming else {
                return ""
            }
            return lastItem.text
        }()
        let normalizedDelta = CodexProviderHelpers.normalizedAssistantDeltaForAppend(
            existingText: existingAssistantText + session.pendingAssistantDelta,
            delta: delta
        )
        session.pendingAssistantDelta += normalizedDelta
        guard session.assistantDeltaFlushTask == nil else { return }
        session.assistantDeltaTaskGeneration &+= 1
        let taskGeneration = session.assistantDeltaTaskGeneration
        let assistantDeltaFlushDelayNanos = assistantDeltaFlushDelayNanos
        session.assistantDeltaFlushTask = Task { @MainActor [weak self, session] in
            do {
                try await Task.sleep(nanoseconds: assistantDeltaFlushDelayNanos)
            } catch {
                return
            }
            guard session.assistantDeltaTaskGeneration == taskGeneration,
                  Self.flushPendingAssistantDeltaState(session)
            else { return }
            session.assistantDeltaFlushGeneration &+= 1
            self?.viewModel?.requestAssistantPresentationRefresh(
                session: session,
                sourceItemsRevision: session.sourceItemsRevision,
                flushGeneration: session.assistantDeltaFlushGeneration
            )
        }
    }

    private static func clearPendingAssistantDeltaState(_ session: AgentTabSession) {
        session.pendingAssistantDelta = ""
        session.assistantDeltaTaskGeneration &+= 1
        session.assistantDeltaFlushTask?.cancel()
        session.assistantDeltaFlushTask = nil
    }

    @discardableResult
    private static func flushPendingAssistantDeltaState(_ session: AgentTabSession) -> Bool {
        guard !session.pendingAssistantDelta.isEmpty else { return false }
        let delta = session.pendingAssistantDelta
        let scope = session.pendingCodexAssistantScope
        clearPendingAssistantDeltaState(session)
        applyAssistantDelta(delta, scope: scope, session: session)
        return true
    }

    private func clearPendingAssistantDelta(_ session: AgentTabSession) {
        Self.clearPendingAssistantDeltaState(session)
        session.pendingCodexAssistantScope = nil
    }

    #if DEBUG
        func test_enqueueAssistantDelta(_ delta: String, session: AgentTabSession) {
            enqueueAssistantDelta(delta, session: session)
        }
    #endif

    func flushPendingAssistantDelta(_ session: AgentTabSession) {
        guard !session.pendingAssistantDelta.isEmpty || session.assistantDeltaFlushTask != nil else { return }
        guard Self.flushPendingAssistantDeltaState(session) else {
            Self.clearPendingAssistantDeltaState(session)
            return
        }
        session.assistantDeltaFlushGeneration &+= 1
        viewModel?.requestAssistantPresentationRefresh(
            session: session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
    }

    @discardableResult
    private static func endActiveAssistantSegmentState(_ session: AgentTabSession) -> Bool {
        session.mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].kind == .assistant && items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    private func sealAssistantBoundary(_ session: AgentTabSession) {
        let didFlush = Self.flushPendingAssistantDeltaState(session)
        let didSeal = Self.endActiveAssistantSegmentState(session)
        session.pendingCodexAssistantScope = nil
        guard didFlush || didSeal else { return }
        session.assistantDeltaFlushGeneration &+= 1
        viewModel?.requestAssistantPresentationRefresh(
            session: session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
    }

    private static func applyAssistantDelta(
        _ delta: String,
        scope: CodexNativeSessionController.ItemScope?,
        session: AgentTabSession
    ) {
        let targetIndex: Int? = {
            if let scope,
               let rowID = session.codexAssistantRowIDByScope[scope],
               let index = session.items.firstIndex(where: { $0.id == rowID })
            {
                return index
            }
            guard let index = session.items.indices.last,
                  session.items[index].kind == .assistant,
                  session.items[index].isStreaming
            else {
                return nil
            }
            return index
        }()
        if let targetIndex {
            session.mutateItem(at: targetIndex) { item in
                item.text += CodexProviderHelpers.normalizedAssistantDeltaForAppend(
                    existingText: item.text,
                    delta: delta
                )
            }
            if let scope {
                session.codexAssistantRowIDByScope[scope] = session.items[targetIndex].id
            }
        } else {
            guard AgentDisplayableText.hasDisplayableBody(delta) else { return }
            var assistantItem = AgentChatItem.assistant(delta, sequenceIndex: session.nextSequenceIndex)
            assistantItem.isStreaming = true
            session.appendItem(assistantItem)
            if let scope {
                session.codexAssistantRowIDByScope[scope] = assistantItem.id
            }
        }
    }

    private func reconcileAssistantCompletion(
        _ payload: CodexNativeSessionController.AssistantCompletionPayload,
        session: AgentTabSession
    ) {
        if session.pendingCodexAssistantScope == payload.scope {
            flushPendingAssistantDelta(session)
            session.pendingCodexAssistantScope = nil
        } else if !session.pendingAssistantDelta.isEmpty
            || session.assistantDeltaFlushTask != nil
            || session.items.last.map({ $0.kind == .assistant && $0.isStreaming }) == true
        {
            sealAssistantBoundary(session)
        }

        var didChange = false
        if let rowID = session.codexAssistantRowIDByScope[payload.scope],
           let index = session.items.firstIndex(where: { $0.id == rowID })
        {
            if !AgentDisplayableText.hasDisplayableBody(payload.text) {
                _ = session.removeItem(at: index)
                session.codexAssistantRowIDByScope.removeValue(forKey: payload.scope)
                didChange = true
            } else {
                let existingText = session.items[index].text
                let existingUTF8 = existingText.utf8
                let completedUTF8 = payload.text.utf8
                var reconciledText = existingText
                if !completedUTF8.elementsEqual(existingUTF8) {
                    if completedUTF8.starts(with: existingUTF8) {
                        reconciledText += String(decoding: completedUTF8.dropFirst(existingUTF8.count), as: UTF8.self)
                    } else {
                        reconciledText = payload.text
                    }
                }
                if reconciledText != existingText || session.items[index].isStreaming {
                    session.mutateItem(at: index) { item in
                        item.text = reconciledText
                        item.isStreaming = false
                    }
                    didChange = true
                }
            }
        } else if AgentDisplayableText.hasDisplayableBody(payload.text) {
            var assistantItem = AgentChatItem.assistant(
                payload.text,
                sequenceIndex: session.nextSequenceIndex
            )
            assistantItem.isStreaming = false
            session.appendItem(assistantItem)
            session.codexAssistantRowIDByScope[payload.scope] = assistantItem.id
            didChange = true
        }

        guard didChange else { return }
        session.assistantDeltaFlushGeneration &+= 1
        viewModel?.requestAssistantPresentationRefresh(
            session: session,
            sourceItemsRevision: session.sourceItemsRevision,
            flushGeneration: session.assistantDeltaFlushGeneration
        )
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
        guard session.runningStatusText != value || session.runningStatusSource != normalizedSource else { return }
        session.runningStatusText = value
        session.runningStatusSource = normalizedSource
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: urgent)
    }

    private static func reasoningAggregationKey(
        for payload: CodexNativeSessionController.ReasoningDeltaPayload
    ) -> String? {
        let trimmedItemID = payload.itemID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let itemID = trimmedItemID, !itemID.isEmpty, let index = payload.index {
            return "reasoning:\(itemID):\(index)"
        }
        if let itemID = trimmedItemID, !itemID.isEmpty {
            return itemID
        }
        if let groupID = payload.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty {
            return normalizedReasoningGroupID(groupID) ?? groupID
        }
        if let index = payload.index {
            return "reasoning-\(index)"
        }
        return nil
    }

    private static func normalizedReasoningGroupID(_ groupID: String) -> String? {
        for prefix in ["summary:", "text:"] where groupID.hasPrefix(prefix) {
            let suffix = groupID.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !suffix.isEmpty else { return nil }
            return "reasoning:\(suffix)"
        }
        return nil
    }

    private static func latestReasoningSummaryTitle(
        from markdown: String,
        maxTitleLength: Int = 80
    ) -> String? {
        let normalized = ReasoningTextFormatter.normalize(markdown)
        var latestTitle: String?
        for line in normalized.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("**"), trimmed.hasSuffix("**"), trimmed.count > 4 else {
                continue
            }
            let title = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= maxTitleLength else {
                continue
            }
            latestTitle = title
        }
        return latestTitle
    }

    private static func hasPendingReasoningTitle(_ markdown: String) -> Bool {
        guard let firstLine = markdown
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty })
        else {
            return false
        }
        return firstLine.hasPrefix("**") && !firstLine.hasSuffix("**")
    }

    private static func parseReasoningSummary(
        from markdown: String,
        maxTitleLength: Int = 80
    ) -> (title: String, bodyMarkdown: String?)? {
        let normalized = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let lines = normalized.components(separatedBy: .newlines)
        guard let firstIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        let firstLine = lines[firstIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        guard firstLine.hasPrefix("**"), firstLine.hasSuffix("**"), firstLine.count > 4 else { return nil }
        let rawTitle = String(firstLine.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTitle.isEmpty, rawTitle.count <= maxTitleLength else { return nil }
        let remainingLines = Array(lines[(firstIndex + 1)...])
        let body = remainingLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (rawTitle, body.isEmpty ? nil : body)
    }

    private static func shouldUseReasoningSummaryAsStatus(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60, let firstWord = trimmed.split(whereSeparator: \.isWhitespace).first else { return false }
        let normalizedFirstWord = firstWord
            .trimmingCharacters(in: CharacterSet(charactersIn: ":.,!?()[]{}\"'“”‘’"))
            .lowercased()
        return normalizedFirstWord.hasSuffix("ing")
    }

    private static func renderedReasoningMarkdown(
        for segment: AgentTabSession.CodexReasoningSegmentState
    ) -> String? {
        let summary = segment.summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = segment.bodyMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty,
           let parsed = parseReasoningSummary(from: summary),
           parsed.bodyMarkdown == nil,
           body.isEmpty
        {
            return nil
        }
        if !summary.isEmpty, hasPendingReasoningTitle(summary), body.isEmpty {
            return nil
        }
        let parts = [summary, body].filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n\n")
    }

    @discardableResult
    private func upsertReasoningTranscript(
        for key: String,
        session: AgentTabSession
    ) -> Bool {
        guard var segment = session.codexReasoningSegmentsByKey[key] else { return false }
        guard let markdown = Self.renderedReasoningMarkdown(for: segment) else {
            session.codexReasoningSegmentsByKey[key] = segment
            return false
        }
        if let transcriptItemID = segment.transcriptItemID,
           let index = session.items.firstIndex(where: { $0.id == transcriptItemID })
        {
            guard session.items[index].text != markdown || !session.items[index].isStreaming else {
                return false
            }
            session.mutateItem(at: index) { item in
                item.text = markdown
                item.isStreaming = true
            }
            session.codexReasoningSegmentsByKey[key] = segment
            return true
        }
        var thinkingItem = AgentChatItem.thinking(markdown, sequenceIndex: session.nextSequenceIndex)
        thinkingItem.isStreaming = true
        session.appendItem(thinkingItem)
        segment.transcriptItemID = thinkingItem.id
        session.codexReasoningSegmentsByKey[key] = segment
        return true
    }

    private func applyReasoningDelta(
        _ payload: CodexNativeSessionController.ReasoningDeltaPayload,
        session: AgentTabSession
    ) {
        guard !payload.text.isEmpty else { return }
        let key = Self.reasoningAggregationKey(for: payload) ?? UUID().uuidString
        var segment = session.codexReasoningSegmentsByKey[key] ?? .init()
        let previousStatusTitle = segment.statusTitle
        switch payload.kind {
        case .summary:
            segment.summaryMarkdown += payload.text
            segment.summaryMarkdown = ReasoningTextFormatter.normalize(segment.summaryMarkdown)
        case .text:
            segment.bodyMarkdown += payload.text
        }
        if let title = Self.latestReasoningSummaryTitle(from: segment.summaryMarkdown),
           Self.shouldUseReasoningSummaryAsStatus(title)
        {
            segment.statusTitle = title
        } else {
            segment.statusTitle = nil
        }
        session.codexReasoningSegmentsByKey[key] = segment
        let didUpdateTranscript = upsertReasoningTranscript(for: key, session: session)
        if let title = segment.statusTitle {
            setRunningStatus(title, source: .reasoning, session: session, urgent: true)
        } else if let previousStatusTitle,
                  session.runningStatusSource == .reasoning,
                  session.runningStatusText == previousStatusTitle
        {
            setRunningStatus(nil, source: nil, session: session, urgent: true)
        }
        if didUpdateTranscript {
            viewModel?.requestUIRefresh(tabID: session.tabID)
        }
    }

    private static func insertTranscriptItem(
        _ item: AgentChatItem,
        at index: Int,
        session: AgentTabSession
    ) {
        var insertedItem = item
        session.mutateItemsBatch { items in
            let insertionIndex = min(max(index, 0), items.count)
            guard insertionIndex < items.count else {
                insertedItem.sequenceIndex = session.nextSequenceIndex
                items.append(insertedItem)
                return
            }
            let insertionSequence = items[insertionIndex].sequenceIndex
            for shiftedIndex in insertionIndex ..< items.count {
                items[shiftedIndex].sequenceIndex += 1
            }
            insertedItem.sequenceIndex = insertionSequence
            items.insert(insertedItem, at: insertionIndex)
        }
    }

    private func reconcileReasoningCompletion(
        _ payload: CodexNativeSessionController.ReasoningCompletionPayload,
        session: AgentTabSession
    ) {
        let itemID = payload.scope.itemID
        let keyPrefix = "reasoning:\(itemID):"
        let count = max(payload.summary.count, payload.content.count)
        let authoritativeKeys = Set((0 ..< count).map { "\(keyPrefix)\($0)" })
        let existingKeys = session.codexReasoningSegmentsByKey.keys.filter {
            $0 == itemID || $0 == "reasoning:\(itemID)" || $0.hasPrefix(keyPrefix)
        }
        var didChange = false
        for key in existingKeys where !authoritativeKeys.contains(key) {
            if let rowID = session.codexReasoningSegmentsByKey[key]?.transcriptItemID,
               let index = session.items.firstIndex(where: { $0.id == rowID })
            {
                _ = session.removeItem(at: index)
                didChange = true
            }
            session.codexReasoningSegmentsByKey.removeValue(forKey: key)
        }

        var latestStatusTitle: String?
        for index in 0 ..< count {
            let key = "\(keyPrefix)\(index)"
            let summary = index < payload.summary.count
                ? ReasoningTextFormatter.normalize(payload.summary[index])
                : ""
            let content = index < payload.content.count ? payload.content[index] : ""
            var segment = session.codexReasoningSegmentsByKey[key] ?? .init()
            let previousRowID = segment.transcriptItemID
            segment.summaryMarkdown = summary
            segment.bodyMarkdown = content
            if let title = Self.latestReasoningSummaryTitle(from: summary),
               Self.shouldUseReasoningSummaryAsStatus(title)
            {
                segment.statusTitle = title
                latestStatusTitle = title
            } else {
                segment.statusTitle = nil
            }
            session.codexReasoningSegmentsByKey[key] = segment

            guard let markdown = Self.renderedReasoningMarkdown(for: segment) else {
                if let previousRowID,
                   let rowIndex = session.items.firstIndex(where: { $0.id == previousRowID })
                {
                    _ = session.removeItem(at: rowIndex)
                    segment.transcriptItemID = nil
                    session.codexReasoningSegmentsByKey[key] = segment
                    didChange = true
                }
                continue
            }
            if let previousRowID,
               let rowIndex = session.items.firstIndex(where: { $0.id == previousRowID })
            {
                if session.items[rowIndex].text != markdown || session.items[rowIndex].isStreaming {
                    session.mutateItem(at: rowIndex) { item in
                        item.text = markdown
                        item.isStreaming = false
                    }
                    didChange = true
                }
            } else {
                var thinkingItem = AgentChatItem.thinking(
                    markdown,
                    sequenceIndex: session.nextSequenceIndex
                )
                thinkingItem.isStreaming = false
                let higherRowIndex = ((index + 1) ..< count).compactMap { higherIndex -> Int? in
                    let higherKey = "\(keyPrefix)\(higherIndex)"
                    guard let rowID = session.codexReasoningSegmentsByKey[higherKey]?.transcriptItemID else {
                        return nil
                    }
                    return session.items.firstIndex(where: { $0.id == rowID })
                }.min()
                let lowerRowIndex = (0 ..< index).reversed().compactMap { lowerIndex -> Int? in
                    let lowerKey = "\(keyPrefix)\(lowerIndex)"
                    guard let rowID = session.codexReasoningSegmentsByKey[lowerKey]?.transcriptItemID else {
                        return nil
                    }
                    return session.items.firstIndex(where: { $0.id == rowID })
                }.first
                if let insertionIndex = higherRowIndex ?? lowerRowIndex.map({ $0 + 1 }) {
                    Self.insertTranscriptItem(thinkingItem, at: insertionIndex, session: session)
                } else {
                    session.appendItem(thinkingItem)
                }
                segment.transcriptItemID = thinkingItem.id
                session.codexReasoningSegmentsByKey[key] = segment
                didChange = true
            }
        }

        if let latestStatusTitle {
            setRunningStatus(latestStatusTitle, source: .reasoning, session: session, urgent: true)
        } else if session.runningStatusSource == .reasoning {
            setRunningStatus(nil, source: nil, session: session, urgent: true)
        }
        if didChange {
            viewModel?.requestUIRefresh(tabID: session.tabID)
        }
    }

    private func finalizeStreamingItems(in session: AgentTabSession) {
        session.mutateItemsBatch(touchActivity: false) { items in
            for index in items.indices where items[index].isStreaming {
                items[index].isStreaming = false
            }
        }
    }

    private func drainCodexTerminalOutput(
        _ session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        flushCommandExecutionRunningUpdates(session: session)
        flushPendingAssistantDelta(session)
        finalizeStreamingItems(in: session)
        finalizePendingToolCalls(in: session, turnStatus: turnStatus)
        finalizeLingeringRunningCommandExecutionResults(in: session, turnStatus: turnStatus)
        reconcilePersistedCodexCommandStatusIfNeeded(session: session, force: true)
        session.bumpProviderTerminalDrainGeneration()
    }

    private func finalizeCodexRun(
        _ session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus,
        reason: String,
        errorMessage: String? = nil,
        failureReason: AgentRunMCPSnapshot.FailureReason? = nil,
        notifyOnCompleted: Bool = true,
        deleteDeferredFilesWhenFailureHasNoInFlight: Bool = false,
        attachmentReservationID: UUID? = nil,
        expectedOwnership: AgentRunOwnership? = nil,
        providerSuccessor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = nil,
        droppedQueuedSteer: Bool = false
    ) async {
        // A caller settling a specific attempt must not settle whichever attempt owns the
        // session by the time it gets here.
        if let expectedOwnership, session.activeRunOwnership != expectedOwnership {
            return
        }
        guard let ownership = session.activeRunOwnership,
              let terminalCommitBarrier,
              let terminalSessionBinder
        else {
            return
        }
        let expectedRunID = session.runID
        drainCodexTerminalOutput(session, turnStatus: turnStatus)

        clearCodexRecoveryAttempt(
            for: session.runID,
            runAttemptID: ownership.attemptID
        )
        codexSignInRefreshedAttemptIDs.remove(ownership.attemptID)
        clearCodexPendingAuthRetryTurn(session)
        resetTrackedCodexTurns(session)
        let droppedQueuedSteer = abandonCodexFallbackQueueAtRunEnd(session: session) || droppedQueuedSteer
        resetCodexWatchdogState(session)
        clearCodexNativeToolLiveness(session)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingCodexAssistantScope = nil
        session.codexAssistantRowIDByScope.removeAll()
        clearCodexPendingInteractions(in: session)

        let terminalState: AgentSessionRunState = switch turnStatus {
        case .completed:
            // An agent that was told its message is queued reads the outcome in the run's result.
            droppedQueuedSteer ? .failed : .completed
        case .interrupted:
            .cancelled
        case .failed:
            .failed
        }
        let attachmentDisposition: AgentModeViewModel.AttachmentTurnDisposition = if turnStatus == .failed {
            if deleteDeferredFilesWhenFailureHasNoInFlight,
               case .idle = session.attachmentTurnState
            {
                .deleteFiles
            } else {
                .restoreToPending
            }
        } else {
            .deleteFiles
        }
        let request = AgentRunTerminalCommitBarrier.Request(
            binding: terminalSessionBinder(session),
            ownership: ownership,
            expectedRunID: expectedRunID,
            terminalState: terminalState,
            source: "codex.finalize.\(reason)",
            errorText: errorMessage,
            failureReason: turnStatus == .failed ? failureReason : nil,
            attachmentReservationID: attachmentReservationID,
            attachmentDisposition: attachmentDisposition,
            finalizeNonCodexUsage: false,
            supportsFollowUp: false,
            providerSuccessor: providerSuccessor,
            notifyTurnComplete: turnStatus == .completed && notifyOnCompleted,
            providerDrainGeneration: session.providerTerminalDrainGeneration,
            providerBuffersAreDrained: { [weak self] in
                self?.codexTerminalBuffersAreDrained(session) == true
            },
            postCommit: { [weak self] in
                guard let self else { return }
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
                settleCodexComputerUseActivationAfterTurn(session, reason: reason)
                if session.codexController != nil {
                    scheduleCodexIdleShutdownIfNeeded(for: session, reason: reason)
                }
            }
        )
        _ = await terminalCommitBarrier.commit(request)
        // After the commit, because a start that settles its own failure runs inside its recovery.
        if codexSignInRecoveriesByTabID[session.tabID]?.ownership == ownership {
            cancelCodexSignInRecovery(for: session.tabID)
        }
        if let providerSuccessor {
            scheduleCodexFallbackSuccessorRetryIfNeeded(
                session: session,
                request: request,
                providerSuccessor: providerSuccessor
            )
        }
    }

    private func settleCodexComputerUseActivationAfterTurn(
        _ session: AgentTabSession,
        reason: String
    ) {
        let hadActivation = session.pendingCodexComputerUseActivation != nil
        session.pendingCodexComputerUseActivation = nil
        guard session.codexControllerFeatureState?.computerUseEnabled == true else { return }
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: session.codexController,
            source: "computer-use-turn-finished-\(reason)"
        )
        if hadActivation {
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        }
    }

    private func codexEventScopeMatches(
        _ event: CodexNativeSessionController.Event,
        session: AgentTabSession
    ) -> Bool {
        let scope: (threadID: String?, turnID: String?, itemID: String?)? = switch event {
        case let .canonicalAssistantDelta(_, itemScope):
            (nil, itemScope.turnID, itemScope.itemID)
        case let .assistantCompleted(payload):
            (nil, payload.scope.turnID, payload.scope.itemID)
        case let .reasoningDelta(payload) where payload.scope != nil:
            (nil, payload.scope?.turnID, payload.scope?.itemID)
        case let .reasoningCompleted(payload):
            (nil, payload.scope.turnID, payload.scope.itemID)
        case let .livenessActivity(activity):
            (activity.threadID, activity.turnID, activity.itemID)
        case let .errorNotification(notification):
            (notification.threadID, notification.turnID, notification.itemID)
        default:
            nil
        }
        guard let scope else { return true }
        if let threadID = scope.threadID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !threadID.isEmpty,
           threadID != session.codexConversationID
        {
            return false
        }
        if let turnID = scope.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !turnID.isEmpty
        {
            guard turnID == session.codexAuthoritativeActiveTurn?.turnID else {
                return false
            }
        }
        if scope.itemID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           session.codexAuthoritativeActiveTurn == nil,
           session.codexAnonymousActiveTurn == nil
        {
            return false
        }
        return true
    }

    private func handleCodexNativeEvent(
        _ event: CodexNativeSessionController.Event,
        session: AgentTabSession,
        sourceController: (any CodexSessionControlling)? = nil
    ) async {
        AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] handleEvent \(debugCodexEventSummary(event)) tab=\(session.tabID)")
        if let sourceController {
            guard let activeController = session.codexController,
                  Self.sameCodexControllerInstance(activeController, sourceController)
            else {
                #if DEBUG
                    if AgentModePerfDiagnostics.isEnabled {
                        let metricKind = codexEventMetricKind(event)
                        AgentModePerfDiagnostics.increment("provider.codex.event.staleDropped.\(metricKind)", tabID: session.tabID)
                        AgentModePerfDiagnostics.event("provider.codex.event.staleDropped", tabID: session.tabID, fields: ["kind": metricKind])
                    }
                #endif
                return
            }
        }
        guard codexEventScopeMatches(event, session: session) else {
            #if DEBUG
                let metricKind = codexEventMetricKind(event)
                AgentModePerfDiagnostics.increment("provider.codex.event.staleScopeDropped.\(metricKind)", tabID: session.tabID)
            #endif
            return
        }
        if let ownership = session.activeRunOwnership {
            let progress: (kind: AgentRunLivenessSignalKind, stage: AgentRunLifecycleStage, retryIntent: AgentRunRetryIntent) = switch event {
            case let .livenessActivity(activity):
                switch activity.kind {
                case .mcpToolProgress, .commandOrProcessOutput, .processExited:
                    (.toolActivity, .running, .none)
                case .serverRequestResolved:
                    (.interaction, .running, .none)
                default:
                    (.providerEvent, .running, .none)
                }
            case let .errorNotification(notification) where notification.willRetry == true:
                (.providerEvent, .retrying, .providerManaged)
            default:
                (.providerEvent, .running, .none)
            }
            session.recordRunProgress(
                ownership: ownership,
                kind: progress.kind,
                stage: progress.stage,
                retryIntent: progress.retryIntent
            )
        }
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                let metricKind = codexEventMetricKind(event)
                AgentModePerfDiagnostics.increment("provider.codex.event.accepted.\(metricKind)", tabID: session.tabID)
                AgentModePerfDiagnostics.event(
                    "provider.codex.event.accepted",
                    tabID: session.tabID,
                    fields: [
                        "kind": metricKind,
                        "active": String(session.runState.isActive)
                    ]
                )
            }
        #endif
        let eventTimestamp = Date()
        session.codexLastEventAt = eventTimestamp
        recordCodexWatchdogProgress(for: session, at: eventTimestamp)
        defer {
            updateCodexStallWatchdogState(for: session)
        }
        switch event {
        case let .assistantDelta(delta):
            guard session.runState.isActive, !delta.isEmpty else { return }
            clearCodexPendingAuthRetryTurn(session)
            enqueueAssistantDelta(delta, session: session)
            return
        case let .canonicalAssistantDelta(text, scope):
            guard session.runState.isActive, !text.isEmpty else { return }
            clearCodexPendingAuthRetryTurn(session)
            enqueueAssistantDelta(text, scope: scope, session: session)
            return
        case let .assistantCompleted(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            reconcileAssistantCompletion(payload, session: session)
            return
        case let .reasoningDelta(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            applyReasoningDelta(payload, session: session)
            return
        case let .reasoningCompleted(payload):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            reconcileReasoningCompletion(payload, session: session)
            return
        case let .tokenUsage(usage):
            guard session.runState.isActive else { return }
            viewModel?.applyCodexNativeContextUsage(usage, session: session)
            session.isDirty = true
            viewModel?.requestUIRefresh(tabID: session.tabID, scope: .runtimeMetrics)
            viewModel?.scheduleSaveForCommandOutput(tabID: session.tabID, minInterval: 2.0)
        case let .approvalRequest(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            // Codex awaits each approval independently and parallel tool calls can each ask for
            // one, so a second request may arrive while the first is unanswered. Queue it: an
            // overwritten request would never receive a response and could wedge its turn.
            let alreadyPending = session.pendingApproval?.requestID == request.requestID
            let alreadyQueued = session.queuedApprovalRequests.contains { $0.requestID == request.requestID }
            guard !alreadyPending, !alreadyQueued else { return }
            if session.pendingApproval == nil {
                session.pendingApproval = request
            } else {
                session.queuedApprovalRequests.append(request)
            }
            viewModel?.reconcileInteractiveRunState(session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.publishMCPStateChange(for: session)
        case let .permissionsRequest(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            session.pendingPermissionsRequest = request
            viewModel?.reconcileInteractiveRunState(session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.publishMCPStateChange(for: session)
        case let .mcpElicitationRequest(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            let alreadyPending = session.pendingMCPElicitationRequest?.requestID == request.requestID
            let alreadyQueued = session.queuedMCPElicitationRequests.contains { $0.requestID == request.requestID }
            guard !alreadyPending, !alreadyQueued else { return }
            if session.pendingMCPElicitationRequest == nil {
                session.pendingMCPElicitationRequest = request
            } else {
                session.queuedMCPElicitationRequests.append(request)
            }
            viewModel?.reconcileInteractiveRunState(session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
            viewModel?.publishMCPStateChange(for: session)
        case let .requestUserInput(request):
            guard session.runState.isActive else { return }
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            // Auto-approve RepoPrompt MCP tool approval requests instead of forwarding to the parent agent.
            // Codex expects the literal option label (e.g. "Allow"), not a generic "accept" decision.
            if Self.shouldAutoApproveCodexMCPToolRequest(request) {
                let response = Self.buildAutoApprovalResponse(for: request)
                submitUserInputResponse(session: session, requestID: request.requestID, response: response)
                return
            }
            let alreadyPending = session.pendingUserInputRequest?.requestID == request.requestID
            let alreadyQueued = session.queuedUserInputRequests.contains { $0.requestID == request.requestID }
            guard !alreadyPending, !alreadyQueued else {
                return
            }
            if session.pendingUserInputRequest == nil {
                session.pendingUserInputRequest = request
            } else {
                session.queuedUserInputRequests.append(request)
            }
            viewModel?.reconcileInteractiveRunState(session)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        case let .serverRequestIssue(issue):
            if await recoverCodexSignIn(
                for: session,
                issue: issue,
                message: issue.message,
                sourceController: sourceController
            ) != nil {
                return
            }
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "server-request-\(issue.kind.rawValue)",
                errorMessage: issue.message,
                notifyOnCompleted: false,
                deleteDeferredFilesWhenFailureHasNoInFlight: true
            )
        case let .toolCall(toolName, invocationID, argsJSON):
            guard session.runState.isActive else { return }
            let toolName = AgentToolNamePolicy.accepted(toolName) ?? AgentToolNamePolicy.fallbackName
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            noteCodexNativeToolCall(
                toolName: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                session: session,
                at: eventTimestamp
            )
            if AgentToolTrackingSupport.isExplicitRepoPromptTool(toolName) {
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] skip native explicit RepoPrompt toolCall tool=\(toolName)")
                return
            }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
            if Self.normalizedExternalToolName(toolName) == "bash" {
                let didUpdate = ensureLiveBashExecutionState(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    processID: Self.extractProcessIDFromArgsJSON(argsJSON),
                    session: session,
                    observedAt: eventTimestamp
                ) != nil
                if didUpdate {
                    AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] ensure bash anchor/live-state tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") liveCount=\(session.bashLiveExecutionByKey.count) totalItems=\(session.items.count)")
                    viewModel?.requestUIRefresh(tabID: session.tabID)
                }
                return
            }
            let toolItem = AgentChatItem.toolCall(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(toolItem)
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] append toolCall tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") argsChars=\(argsJSON?.count ?? 0) totalItems=\(session.items.count)")
            viewModel?.requestUIRefresh(tabID: session.tabID)
        case let .toolResult(toolName, invocationID, argsJSON, resultJSON, isError):
            guard session.runState.isActive else { return }
            let toolName = AgentToolNamePolicy.accepted(toolName) ?? AgentToolNamePolicy.fallbackName
            clearCodexPendingAuthRetryTurn(session)
            sealAssistantBoundary(session)
            if AgentToolTrackingSupport.isExplicitRepoPromptTool(toolName) {
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] skip native explicit RepoPrompt toolResult tool=\(toolName)")
                return
            }
            let parsedBashResult = Self.normalizedExternalToolName(toolName) == "bash"
                ? BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
                : nil
            if let parsedBashResult, parsedBashResult.isRunning {
                noteCodexNativeToolCall(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    session: session,
                    at: eventTimestamp
                )
                noteCodexNativeToolRunningSignal(
                    invocationID: invocationID,
                    processID: parsedBashResult.processID,
                    session: session,
                    at: eventTimestamp
                )
            } else {
                completeCodexNativeTool(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    session: session
                )
            }
            guard !AgentToolTrackingSupport.shouldHideToolFromTranscript(toolName) else { return }
            if Self.normalizedExternalToolName(toolName) == "bash" {
                if let parsedBashResult, parsedBashResult.isRunning {
                    if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
                        toolName: toolName,
                        invocationID: invocationID,
                        argsJSON: argsJSON,
                        processID: parsedBashResult.processID,
                        appendedOutput: BashToolResultParser.parse(raw: resultJSON, argsJSON: argsJSON).output,
                        session: session
                    ) {
                        guard terminalApplyResult.didChange else { return }
                        viewModel?.requestUIRefresh(tabID: session.tabID)
                        viewModel?.scheduleSave(for: session.tabID)
                        return
                    }
                    let didUpdateLive = upsertLiveBashExecution(
                        toolName: toolName,
                        invocationID: invocationID,
                        argsJSON: argsJSON,
                        parsedResult: Self.parsedBashLivenessResult(metadata: parsedBashResult, argsJSON: argsJSON),
                        metadata: parsedBashResult,
                        session: session,
                        observedAt: eventTimestamp
                    )
                    let shouldMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
                    let didMaterialize = shouldMaterializeRunningOutput
                        ? (existingBashExecutionLookup(
                            invocationID: invocationID,
                            processID: parsedBashResult.processID,
                            fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON),
                            session: session
                        ).map { materializeRunningBashExecution($0.state, session: session) } ?? false)
                        : false
                    if didUpdateLive || didMaterialize {
                        viewModel?.requestUIRefresh(
                            tabID: session.tabID,
                            scope: shouldMaterializeRunningOutput ? .full : .transcriptRuntime
                        )
                    }
                    return
                }
                if finalizeLiveBashExecution(
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    statusWord: parsedBashResult?.statusWord ?? (isError == true ? "failed" : "completed"),
                    isError: isError,
                    session: session,
                    observedAt: eventTimestamp
                ) {
                    AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] finalize bash toolResult tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") liveCount=\(session.bashLiveExecutionByKey.count)")
                    viewModel?.requestUIRefresh(tabID: session.tabID)
                    viewModel?.scheduleSave(for: session.tabID)
                }
                return
            }
            let shouldMirrorTextPayload = true
            let mergedResultJSON: (String?) -> String = { _ in resultJSON }
            // Resolve matching transcript item across all match paths.
            let matchedIndex: Int? = {
                if let invocationID,
                   let index = session.items.lastIndex(where: { $0.toolInvocationID == invocationID })
                {
                    return index
                }
                if let idx = CodexNativeSessionController.matchingBashToolResultIndex(
                    in: session.items,
                    toolName: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON
                ) {
                    return idx
                }
                guard invocationID == nil else { return nil }
                return session.items.lastIndex(where: {
                    $0.kind == .toolCall
                        && $0.toolInvocationID == nil
                        && $0.toolName == toolName
                })
            }()
            // Prevent apply_patch terminal → running regression across all match paths.
            if let matchedIndex, Self.shouldIgnoreApplyPatchRunningRegression(
                existingResultJSON: session.items[matchedIndex].toolResultJSON,
                incomingResultJSON: resultJSON,
                toolName: toolName
            ) {
                return
            }
            if let index = matchedIndex {
                let isInvocationMatch = invocationID != nil
                    && session.items[index].toolInvocationID == invocationID
                var updated = session.items[index]
                updated.kind = .toolResult
                if !isInvocationMatch {
                    updated.toolInvocationID = invocationID ?? updated.toolInvocationID
                }
                updated.toolResultJSON = mergedResultJSON(updated.toolResultJSON)
                updated.toolArgsJSON = argsJSON ?? updated.toolArgsJSON
                updated.toolIsError = isError
                if shouldMirrorTextPayload {
                    updated.text = resultJSON
                }
                session.replaceItem(at: index, with: updated)
            } else {
                let toolResultItem = AgentChatItem.toolResult(
                    name: toolName,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    isError: isError,
                    sequenceIndex: session.nextSequenceIndex
                )
                session.appendItem(toolResultItem)
            }
            reconcileCodexCommandExecutionRunningUpdate(
                toolName: toolName,
                argsJSON: argsJSON,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] apply toolResult tool=\(toolName) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError.map(String.init(describing:)) ?? "nil") resultChars=\(resultJSON.count) totalItems=\(session.items.count)")
            viewModel?.requestUIRefresh(tabID: session.tabID)
        case let .commandExecutionRunning(runningUpdate):
            guard session.runState.isActive
                || shouldApplyCommandExecutionRunningUpdateToInactiveSession(runningUpdate, session: session)
            else { return }
            clearCodexPendingAuthRetryTurn(session)
            if runningUpdate.sealsAssistantBoundary {
                sealAssistantBoundary(session)
            } else {
                flushPendingAssistantDelta(session)
            }
            noteCodexNativeToolRunningSignal(
                invocationID: runningUpdate.invocationID,
                processID: runningUpdate.processID,
                session: session,
                at: eventTimestamp
            )
            enqueueCommandExecutionRunningUpdate(runningUpdate, session: session)
        case let .turnStarted(turnID):
            if let turn = codexRecoveringTurnsByTabID[session.tabID], turn.runAttemptID == session.activeRunAttemptID {
                let namedTurnID = Self.nonBlankTurnID(turnID)
                // Events can arrive before the watchdog knows which thread the new connection opened.
                guard session.codexController?.currentSessionReference?.conversationID == turn.threadID,
                      namedTurnID == nil ? !turn.isUnanswered : turn.turnID == nil || turn.turnID == namedTurnID
                else {
                    recordRejectedCodexTurnStart(reason: "recovering_turn_mismatch", eventTurnID: turnID, session: session)
                    return
                }
            }
            cancelCodexIdleShutdown(for: session.tabID)
            clearStaleCodexPendingInteractionsForNewTurn(turnID, session: session)
            guard let turnKind = installAuthoritativeCodexTurnForStart(
                turnID: turnID,
                session: session,
                sourceController: sourceController
            ) else {
                return
            }
            if let identity = session.codexAuthoritativeActiveTurn {
                bindCodexFallbackQueueToStartedTurn(identity, session: session)
            } else if let turn = session.codexAnonymousActiveTurn,
                      let dispatch = session.codexFallbackDispatchInFlight,
                      turn.threadID == dispatch.originThreadID,
                      turn.controllerGeneration == dispatch.originControllerGeneration,
                      turn.runID == dispatch.originRunID
            {
                _ = markCodexFallbackDispatchStarted(dispatch, session: session)
            }
            let statusText = turnKind == .compact ? "Compacting context…" : "Thinking…"
            setRunningStatus(statusText, source: .transport, session: session, urgent: true)
            session.runState = .running
            viewModel?.setAgentRunActive(session.tabID, isActive: true)
            viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        case let .turnCompleted(turnID, status, failure):
            if bufferCodexTurnCompletionDuringReattachIfNeeded(
                turnID: turnID,
                status: status,
                failure: failure,
                session: session,
                sourceController: sourceController
            ) {
                return
            }
            guard let completion = correlatedCodexTurnKindForCompletion(
                turnID: turnID,
                session: session
            ) else {
                return
            }
            let failureMessage = status == .failed
                ? (failure?.message ?? "Codex turn failed.")
                : nil
            if let failureMessage,
               await recoverCodexSignIn(
                   for: session,
                   issue: nil,
                   message: failureMessage,
                   sourceController: sourceController
               ) != nil
            {
                return
            }
            let turnKind = completion.turnKind
            let completedIdentity = completion.authoritativeIdentity
            // The lifecycle start event can land before the accepted receipt is recorded, in
            // which case it never rebound the queue. Upgrade here so successor matching and
            // blocked-queue abandonment both see the authoritative blocker.
            if let completedIdentity {
                upgradeCodexFallbackHookGateOwnerBlocker(to: completedIdentity, session: session)
            }
            let providerSuccessor = await codexFallbackSuccessorForCompletion(
                turnID: turnID,
                status: status,
                completedIdentity: completedIdentity,
                session: session
            )
            abandonCodexFallbackQueueBlockedByTerminalTurn(
                completedIdentity,
                status: status,
                session: session
            )
            if turnKind == .compact {
                if status == .completed {
                    markCodexContextCompacted(session)
                }
                await finalizeCodexRun(
                    session,
                    turnStatus: status,
                    reason: "compact-turn-completed-\(status)",
                    errorMessage: failureMessage,
                    providerSuccessor: providerSuccessor
                )
                AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] compact turnCompleted turnID=\(turnID ?? "nil") status=\(status) runState=\(session.runState)")
                return
            }
            if session.runState == .cancelled, status != .interrupted {
                return
            }
            if session.runState == .failed, status != .failed {
                return
            }
            await finalizeCodexRun(
                session,
                turnStatus: status,
                reason: "turn-completed-\(status)",
                errorMessage: failureMessage,
                providerSuccessor: providerSuccessor
            )
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] turnCompleted turnID=\(turnID ?? "nil") status=\(status) items=\(session.items.count) runState=\(session.runState)")
        case .contextCompacted:
            markCodexContextCompacted(session)
        case let .livenessActivity(activity):
            guard session.runState.isActive else { return }
            if !activity.activeFlags.isEmpty {
                reconcileCodexReportedWaitingFlags(activity.activeFlags, session: session)
            }
            if activity.kind == .threadStatusChanged,
               activity.activeFlags.isEmpty,
               session.runningStatusSource == .transport
            {
                setRunningStatus("Codex is active…", source: .transport, session: session, urgent: true)
            }
            viewModel?.setAgentRunActive(session.tabID, isActive: true)
            viewModel?.requestUIRefresh(tabID: session.tabID, scope: .runtimeMetrics)
        case let .errorNotification(notification):
            let willRetry: Bool
            if let structuredWillRetry = notification.willRetry {
                willRetry = structuredWillRetry
            } else {
                willRetry = Self.isRetriableStreamErrorMessage(notification.message)
                recordCodexRetryHeuristicFallback(session: session, message: notification.message)
            }
            if willRetry, session.runState.isActive {
                if let ownership = session.activeRunOwnership {
                    session.recordRunProgress(
                        ownership: ownership,
                        kind: .providerEvent,
                        stage: .retrying,
                        retryIntent: .providerManaged
                    )
                }
                setRunningStatus(notification.message, source: .reconnect, session: session, urgent: true)
                viewModel?.setAgentRunActive(session.tabID, isActive: true)
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true, scope: .runtimeMetrics)
                return
            }
            if await recoverCodexSignIn(
                for: session,
                issue: nil,
                message: notification.message,
                sourceController: sourceController
            ) != nil {
                return
            }
            await handleTerminalCodexError(notification.message, session: session)
        case let .error(message):
            let willRetry = Self.isRetriableStreamErrorMessage(message)
            recordCodexRetryHeuristicFallback(session: session, message: message)
            if willRetry, session.runState.isActive {
                if let ownership = session.activeRunOwnership {
                    session.recordRunProgress(
                        ownership: ownership,
                        kind: .providerEvent,
                        stage: .retrying,
                        retryIntent: .providerManaged
                    )
                }
                setRunningStatus(message, source: .reconnect, session: session, urgent: true)
                viewModel?.setAgentRunActive(session.tabID, isActive: true)
                viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true, scope: .runtimeMetrics)
                return
            }
            if await recoverCodexSignIn(
                for: session,
                issue: nil,
                message: message,
                sourceController: sourceController
            ) != nil {
                return
            }
            // The controller ends its event stream right after this error, which ends an active run.
            if message.localizedCaseInsensitiveContains("transport closed") {
                if !session.runState.isActive {
                    retireIdleCodexControllerAfterTransportClosed(session: session, controller: sourceController)
                }
                return
            }
            await handleTerminalCodexError(message, session: session)
        case let .system(message):
            let systemItem = AgentChatItem.system(message, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(systemItem)
            viewModel?.requestUIRefresh(tabID: session.tabID)
        }
    }

    private func retireIdleCodexControllerAfterTransportClosed(
        session: AgentTabSession,
        controller: (any CodexSessionControlling)?
    ) {
        _ = invalidateCodexControllerForReconnect(
            session: session,
            expectedController: controller,
            source: "transport-closed",
            cancelEventTask: false
        )
        setRunningStatus(nil, source: nil, session: session)
        clearCodexPendingInteractions(in: session)
        viewModel?.reconcileInteractiveRunState(session)
        viewModel?.publishMCPStateChange(for: session)
        viewModel?.setAgentRunActive(session.tabID, isActive: false)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.scheduleSave(for: session.tabID)
        scheduleCodexIdleShutdownIfNeeded(for: session, reason: "transport-closed-idle")
    }

    private func handleTerminalCodexError(
        _ message: String,
        session: AgentTabSession
    ) async {
        await finalizeCodexRun(
            session,
            turnStatus: .failed,
            reason: "error",
            errorMessage: message,
            notifyOnCompleted: false,
            deleteDeferredFilesWhenFailureHasNoInFlight: true
        )
    }

    private func recordCodexRetryHeuristicFallback(
        session: AgentTabSession,
        message: String
    ) {
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                AgentModePerfDiagnostics.increment("provider.codex.retry.heuristicFallback", tabID: session.tabID)
                AgentModePerfDiagnostics.event(
                    "provider.codex.retry.heuristicFallback",
                    tabID: session.tabID,
                    fields: ["message": String(message.prefix(160))]
                )
            }
        #endif
    }

    private static func normalizedExternalToolName(_ raw: String?) -> String? {
        guard let acceptedName = AgentToolNamePolicy.accepted(raw) else { return nil }
        let raw = acceptedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lowered = raw.lowercased()
        if let webCanonical = AgentWebToolCanonicalNames.canonicalToolCardName(lowered) {
            return webCanonical
        }
        let suffix = lowered.split(separator: ".").last.map(String.init) ?? lowered
        switch suffix {
        case "local_shell", "shell", "unified_exec", "exec_command", "run_shell_command":
            return "bash"
        default:
            return AgentWebToolCanonicalNames.canonicalToolCardName(suffix) ?? suffix
        }
    }

    private static func initialRunningCommandExecutionJSON(argsJSON: String?) -> String {
        var payload: [String: Any] = [
            "type": "commandExecution",
            "status": "running"
        ]
        if let command = extractCommandFromArgsJSON(argsJSON) {
            payload["command"] = command
        }
        if let processID = extractProcessIDFromArgsJSON(argsJSON) {
            payload["processId"] = processID
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return #"{"type":"commandExecution","status":"running"}"#
    }

    private static func extractCommandFromArgsJSON(_ argsJSON: String?) -> String? {
        guard let argsJSON = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !argsJSON.isEmpty else {
            return nil
        }
        if let data = argsJSON.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: []),
           let command = extractCommandValue(from: value)
        {
            return command
        }
        return argsJSON
    }

    private static func extractCommandValue(from value: Any) -> String? {
        if let object = value as? [String: Any] {
            for key in ["command", "cmd", "input", "text", "value", "argv", "args"] {
                if let command = extractCommandValue(from: object[key] as Any) {
                    return command
                }
            }
            if let invocation = object["invocation"],
               let command = extractCommandValue(from: invocation)
            {
                return command
            }
            if let arguments = object["arguments"],
               let command = extractCommandValue(from: arguments)
            {
                return command
            }
            for nested in object.values {
                if let command = extractCommandValue(from: nested) {
                    return command
                }
            }
            return nil
        }
        if let array = value as? [Any] {
            let parts = array
                .compactMap { element -> String? in
                    if let string = element as? String {
                        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }
                    if let number = element as? NSNumber {
                        let trimmed = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }
                    return nil
                }
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
            for nested in array {
                if let command = extractCommandValue(from: nested) {
                    return command
                }
            }
            return nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\""),
               let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data, options: []),
               let command = extractCommandValue(from: nested)
            {
                return command
            }
            if let unquoted = unquotedCommandText(trimmed) {
                return unquoted
            }
            return trimmed
        }
        if let number = value as? NSNumber {
            let trimmed = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func unquotedCommandText(_ raw: String) -> String? {
        guard raw.count >= 2, let first = raw.first, let last = raw.last, first == last, first == "\"" || first == "'" else {
            return nil
        }
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    private static func extractProcessIDFromArgsJSON(_ argsJSON: String?) -> String? {
        guard let argsJSON = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !argsJSON.isEmpty,
              let data = argsJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return nil
        }
        for key in ["processId", "process_id"] {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            if let value = object[key] as? NSNumber {
                let text = value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    private static func bashExecutionKey(
        invocationID: UUID?,
        fallbackSignature: String?,
        processID: String? = nil
    ) -> String? {
        if let invocationID {
            return "invocation:\(invocationID.uuidString)"
        }
        if let fallbackSignature = fallbackSignature?.trimmingCharacters(in: .whitespacesAndNewlines), !fallbackSignature.isEmpty {
            return "signature:\(fallbackSignature)"
        }
        if let processID = processID?.trimmingCharacters(in: .whitespacesAndNewlines), !processID.isEmpty {
            return "process:\(processID)"
        }
        return nil
    }

    private static func canonicalProcessIDSet(_ raw: String?) -> Set<String> {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        var values: Set<String> = [raw]
        if raw.hasPrefix("session:") {
            let stripped = String(raw.dropFirst("session:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                values.insert(stripped)
            }
        } else {
            values.insert("session:\(raw)")
        }
        return values
    }

    private static func processIDsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        let lhsSet = canonicalProcessIDSet(lhs)
        guard !lhsSet.isEmpty else { return false }
        let rhsSet = canonicalProcessIDSet(rhs)
        guard !rhsSet.isEmpty else { return false }
        return !lhsSet.isDisjoint(with: rhsSet)
    }

    private func existingBashExecutionLookup(
        invocationID: UUID?,
        processID: String?,
        fallbackSignature: String?,
        session: AgentTabSession
    ) -> (key: String, state: AgentModeViewModel.BashLiveExecutionState)? {
        if let invocationID,
           let key = Self.bashExecutionKey(invocationID: invocationID, fallbackSignature: nil),
           let state = session.bashLiveExecutionByKey[key]
        {
            return (key, state)
        }
        if let fallbackSignature,
           let key = Self.bashExecutionKey(invocationID: nil, fallbackSignature: fallbackSignature),
           let state = session.bashLiveExecutionByKey[key]
        {
            return (key, state)
        }
        if let processID,
           let match = session.bashLiveExecutionByKey.first(where: { Self.processIDsMatch($0.value.processID, processID) })
        {
            return (match.key, match.value)
        }
        return nil
    }

    private func bashTranscriptItemIndex(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        session: AgentTabSession
    ) -> Int? {
        if let invocationID,
           let index = session.items.lastIndex(where: {
               $0.toolInvocationID == invocationID && Self.normalizedExternalToolName($0.toolName) == "bash"
           })
        {
            return index
        }
        let normalizedProcessID = processID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedProcessID, !normalizedProcessID.isEmpty {
            return session.items.lastIndex(where: { item in
                guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
                return Self.processIDsMatch(BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON).processID, normalizedProcessID)
            })
        }
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        if let argsMatchedIndex = session.items.lastIndex(where: { item in
            guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
            return Self.canonicalNativeToolFallbackSignature(toolName: item.toolName ?? toolName, argsJSON: item.toolArgsJSON) == fallbackSignature
        }) {
            return argsMatchedIndex
        }
        return nil
    }

    private func shouldApplyCommandExecutionRunningUpdateToInactiveSession(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) -> Bool {
        guard session.selectedAgent == .codexExec else { return false }
        if existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil,
            session: session
        ) != nil {
            return true
        }
        guard let index = bashTranscriptItemIndex(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            session: session
        ) else {
            return false
        }
        let item = session.items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        if metadata.isRunning {
            return true
        }
        return Self.isTerminalBashTranscriptItem(item, metadata: metadata)
    }

    private func canMaterializeRunningBashOutput(for session: AgentTabSession) -> Bool {
        viewModel?.canBuildOrPublishActiveTranscriptBindings(for: session) ?? true
    }

    private static func isTerminalBashTranscriptItem(
        _ item: AgentChatItem,
        metadata: BashToolResultParser.Metadata
    ) -> Bool {
        guard item.kind == .toolResult, !metadata.isRunning else { return false }
        if item.toolIsError != nil {
            return true
        }
        if metadata.exitCode != nil {
            return true
        }
        return AgentTranscriptToolStatusSemantics.isTerminalStatusWord(metadata.statusWord)
    }

    private static func shouldRetainLateRunningOutputForTerminalBashResult(
        _ item: AgentChatItem,
        metadata: BashToolResultParser.Metadata
    ) -> Bool {
        if item.toolIsError == true {
            return true
        }
        if let exitCode = metadata.exitCode, exitCode != 0 {
            return true
        }
        let normalizedStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(metadata.statusWord)
        return normalizedStatus == "failed" || normalizedStatus == "cancelled"
    }

    private func applyLateRunningOutputToTerminalBashResultIfNeeded(
        toolName: String = "bash",
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        appendedOutput: String?,
        session: AgentTabSession
    ) -> LiveBashRunningApplyResult? {
        guard let index = bashTranscriptItemIndex(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: processID,
            session: session
        ) else { return nil }
        let item = session.items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard Self.isTerminalBashTranscriptItem(item, metadata: metadata) else { return nil }
        guard Self.shouldRetainLateRunningOutputForTerminalBashResult(item, metadata: metadata),
              let mergedJSON = Self.commandExecutionTerminalResultJSONByMergingLateOutput(
                  raw: item.toolResultJSON,
                  appendedOutput: appendedOutput
              ),
              mergedJSON != item.toolResultJSON
        else {
            return .noChange
        }
        var updated = item
        updated.toolResultJSON = mergedJSON
        updated.text = mergedJSON
        session.replaceItem(at: index, with: updated)
        return .materializedTranscript
    }

    private static func commandExecutionTerminalResultJSONByMergingLateOutput(
        raw: String?,
        appendedOutput: String?
    ) -> String? {
        guard let incomingOutput = appendedOutput,
              !incomingOutput.isEmpty,
              let raw,
              let data = raw.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let existingOutput = commandExecutionOutputText(from: object)
        guard let mergedOutput = mergeCommandRunningOutput(existing: existingOutput, incoming: incomingOutput),
              mergedOutput != existingOutput
        else { return nil }
        object["aggregatedOutput"] = mergedOutput
        object.removeValue(forKey: "aggregated_output")
        guard JSONSerialization.isValidJSONObject(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: encoded, encoding: .utf8)
        else { return nil }
        return json
    }

    private static func commandExecutionOutputText(from object: [String: Any]) -> String? {
        for key in [
            "aggregatedOutput", "aggregated_output",
            "formattedOutput", "formatted_output",
            "recentOutput", "recent_output",
            "combinedOutput", "combined_output",
            "output", "stdout", "stderr", "text", "message", "content", "result", "log", "logs"
        ] {
            if let value = object[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return value
            }
        }
        return nil
    }

    private func ensureLiveBashExecutionState(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> AgentModeViewModel.BashLiveExecutionState? {
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        let desiredKey = Self.bashExecutionKey(
            invocationID: invocationID,
            fallbackSignature: fallbackSignature,
            processID: processID
        )
        if let existing = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: processID,
            fallbackSignature: fallbackSignature,
            session: session
        ) {
            if existing.key != desiredKey, let desiredKey {
                let migrated = AgentModeViewModel.BashLiveExecutionState(
                    executionKey: desiredKey,
                    transcriptItemID: existing.state.transcriptItemID,
                    toolName: existing.state.toolName,
                    invocationID: invocationID ?? existing.state.invocationID,
                    fallbackSignature: fallbackSignature,
                    processID: processID ?? existing.state.processID,
                    command: existing.state.command,
                    statusWord: existing.state.statusWord,
                    exitCode: existing.state.exitCode,
                    output: existing.state.output,
                    isSummaryOnly: existing.state.isSummaryOnly,
                    lastSignalAt: observedAt
                )
                session.removeBashLiveExecution(forKey: existing.key)
                session.setBashLiveExecution(migrated)
                return migrated
            }
            return existing.state
        }
        guard createAnchorIfNeeded else { return nil }
        var itemIndex: Int
        if let existingIndex = bashTranscriptItemIndex(toolName: toolName, invocationID: invocationID, argsJSON: argsJSON, processID: processID, session: session) {
            itemIndex = existingIndex
            var item = session.items[itemIndex]
            var didChange = false
            if item.kind != .toolResult {
                item.kind = .toolResult
                didChange = true
            }
            if item.toolInvocationID == nil, let invocationID {
                item.toolInvocationID = invocationID
                didChange = true
            }
            if item.toolArgsJSON == nil, let argsJSON {
                item.toolArgsJSON = argsJSON
                didChange = true
            }
            if item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                let runningJSON = Self.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
                item.toolResultJSON = runningJSON
                item.text = runningJSON
                didChange = true
            }
            if didChange {
                session.replaceItem(at: itemIndex, with: item)
            }
        } else {
            let runningJSON = Self.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
            let runningItem = AgentChatItem.toolResult(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: runningJSON,
                isError: false,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(runningItem)
            itemIndex = session.items.count - 1
        }
        let item = session.items[itemIndex]
        let livenessMetadata = metadata ?? BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard let executionKey = desiredKey ?? Self.bashExecutionKey(invocationID: item.toolInvocationID, fallbackSignature: fallbackSignature, processID: livenessMetadata.processID) else {
            return nil
        }
        let state = AgentModeViewModel.BashLiveExecutionState(
            executionKey: executionKey,
            transcriptItemID: item.id,
            toolName: toolName,
            invocationID: invocationID ?? item.toolInvocationID,
            fallbackSignature: fallbackSignature,
            processID: processID ?? livenessMetadata.processID,
            command: Self.extractCommandFromArgsJSON(argsJSON ?? item.toolArgsJSON),
            statusWord: livenessMetadata.statusWord ?? "running",
            exitCode: livenessMetadata.exitCode,
            output: nil,
            isSummaryOnly: livenessMetadata.isSummaryOnly,
            lastSignalAt: observedAt
        )
        session.setBashLiveExecution(state)
        return state
    }

    @discardableResult
    private func upsertLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        parsedResult: BashToolResultParser.ParsedResult,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> Bool {
        guard var state = ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: parsedResult.processID,
            metadata: metadata,
            session: session,
            observedAt: observedAt,
            createAnchorIfNeeded: createAnchorIfNeeded
        ) else {
            return false
        }
        let previous = state
        state.processID = parsedResult.processID ?? state.processID
        state.command = parsedResult.command ?? state.command ?? Self.extractCommandFromArgsJSON(argsJSON)
        state.statusWord = parsedResult.statusWord ?? (parsedResult.isRunning ? "running" : state.statusWord)
        state.exitCode = parsedResult.isRunning ? nil : (parsedResult.exitCode ?? state.exitCode)
        state.output = Self.mergeCommandRunningOutput(existing: state.output, incoming: parsedResult.output)
        state.isSummaryOnly = parsedResult.isRunning ? parsedResult.isSummaryOnly : (state.isSummaryOnly || parsedResult.isSummaryOnly)
        state.lastSignalAt = observedAt
        guard state != previous else { return false }
        session.setBashLiveExecution(state)
        return true
    }

    private static func parsedBashLivenessResult(
        metadata: BashToolResultParser.Metadata,
        argsJSON: String?
    ) -> BashToolResultParser.ParsedResult {
        BashToolResultParser.ParsedResult(
            isRunning: metadata.isRunning,
            command: extractCommandFromArgsJSON(argsJSON),
            statusWord: metadata.statusWord,
            exitCode: metadata.exitCode,
            output: nil,
            processID: metadata.processID,
            isSummaryOnly: metadata.isSummaryOnly
        )
    }

    @discardableResult
    private func applyLiveBashRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        let sourceItemsRevisionBefore = session.sourceItemsRevision
        let liveExecutionsBefore = session.bashLiveExecutionByKey
        let existingLookup = existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil,
            session: session
        )
        let canMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
        let shouldMaterializeToTranscript: Bool = {
            guard canMaterializeRunningOutput else { return false }
            guard let existingLookup, let item = session.items.first(where: { $0.id == existingLookup.state.transcriptItemID }) else {
                return true
            }
            if item.kind != .toolResult || item.toolIsError == true {
                return true
            }
            return !BashToolResultParser.parse(raw: item.toolResultJSON, argsJSON: item.toolArgsJSON).isRunning
        }()
        if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            appendedOutput: runningUpdate.appendedOutput,
            session: session
        ) {
            return terminalApplyResult
        }
        if existingLookup == nil,
           let processID = runningUpdate.processID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !processID.isEmpty,
           let transcriptItem = session.items.last(where: { item in
               guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
               return Self.processIDsMatch(BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON).processID, processID)
           })
        {
            let parsed = BashToolResultParser.parseLivenessMetadata(raw: transcriptItem.toolResultJSON)
            if !parsed.isRunning,
               transcriptItem.toolIsError == false || parsed.exitCode == 0 || parsed.statusWord == "completed"
            {
                return .noChange
            }
        }
        guard var state = existingLookup?.state ?? ensureLiveBashExecutionState(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            session: session,
            observedAt: observedAt
        ) else {
            return .noChange
        }
        let previous = state
        state.processID = runningUpdate.processID ?? state.processID
        state.statusWord = "running"
        state.exitCode = nil
        state.isSummaryOnly = false
        state.output = Self.mergeCommandRunningOutput(existing: state.output, incoming: runningUpdate.appendedOutput)
        state.lastSignalAt = observedAt
        guard state != previous else {
            if session.sourceItemsRevision != sourceItemsRevisionBefore {
                return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
            }
            if session.bashLiveExecutionByKey != liveExecutionsBefore {
                return .liveStateOnly
            }
            return .noChange
        }
        session.setBashLiveExecution(state)
        if shouldMaterializeToTranscript {
            if materializeRunningBashExecution(state, session: session) {
                return .materializedTranscript
            }
        }
        if session.sourceItemsRevision != sourceItemsRevisionBefore {
            return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
        }
        return .liveStateOnly
    }

    @discardableResult
    private func materializeRunningBashExecution(
        _ state: AgentModeViewModel.BashLiveExecutionState,
        session: AgentTabSession
    ) -> Bool {
        guard let index = session.items.firstIndex(where: { $0.id == state.transcriptItemID }) else {
            return false
        }
        var item = session.items[index]
        let nextJSON = state.renderedResultJSON
        let desiredIsError = item.toolIsError == true
        let shouldUpdate = item.kind != .toolResult
            || item.toolResultJSON != nextJSON
            || item.toolIsError != desiredIsError
            || item.toolInvocationID != state.invocationID
            || item.toolName != state.toolName
        guard shouldUpdate else { return false }
        item.kind = .toolResult
        item.toolName = state.toolName
        item.toolInvocationID = state.invocationID ?? item.toolInvocationID
        item.toolResultJSON = nextJSON
        item.toolIsError = desiredIsError
        item.text = nextJSON
        session.replaceItem(at: index, with: item)
        return true
    }

    @discardableResult
    private func finalizeLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        resultJSON: String?,
        statusWord: String,
        isError: Bool?,
        session: AgentTabSession,
        observedAt: Date
    ) -> Bool {
        flushPendingCommandRunningUpdatesBeforeFinalization(session: session, observedAt: observedAt)
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        guard let liveState = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: metadata.processID,
            fallbackSignature: fallbackSignature,
            session: session
        )?.state ?? ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: metadata.processID,
            session: session,
            observedAt: observedAt
        ) else {
            return false
        }
        guard let index = session.items.firstIndex(where: { $0.id == liveState.transcriptItemID }) else {
            session.removeBashLiveExecution(forKey: liveState.executionKey)
            return false
        }
        var item = session.items[index]
        let baseJSON = liveState.renderedResultJSON
        let finalJSON: String = if let resultJSON, !resultJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            CodexNativeSessionController.mergeCommandExecutionCompletionPayload(
                existing: baseJSON,
                incoming: resultJSON,
                argsJSON: argsJSON ?? item.toolArgsJSON
            )
        } else {
            Self.withCommandExecutionTerminalStatus(raw: baseJSON, status: statusWord)
        }
        item.kind = .toolResult
        item.toolInvocationID = invocationID ?? item.toolInvocationID
        item.toolArgsJSON = argsJSON ?? item.toolArgsJSON
        item.toolResultJSON = finalJSON
        item.toolIsError = isError ?? item.toolIsError
        item.text = finalJSON
        session.replaceItem(at: index, with: item)
        session.removeBashLiveExecution(forKey: liveState.executionKey)
        return true
    }

    private func rebuildLiveBashExecutionState(from session: AgentTabSession) {
        session.clearBashLiveExecutions()
        for item in session.items {
            guard item.kind == .toolResult, Self.normalizedExternalToolName(item.toolName) == "bash" else { continue }
            let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            if metadata.isRunning {
                _ = upsertLiveBashExecution(
                    toolName: item.toolName ?? "bash",
                    invocationID: item.toolInvocationID,
                    argsJSON: item.toolArgsJSON,
                    parsedResult: Self.parsedBashLivenessResult(metadata: metadata, argsJSON: item.toolArgsJSON),
                    metadata: metadata,
                    session: session,
                    observedAt: item.timestamp
                )
            }
        }
    }

    private func commandRunningUpdateKey(_ update: CodexNativeSessionController.CommandExecutionRunningUpdate) -> String {
        if let processID = update.processID, !processID.isEmpty {
            return "process:\(processID)"
        }
        if let invocationID = update.invocationID {
            return "invocation:\(invocationID.uuidString)"
        }
        return "unknown"
    }

    @discardableResult
    private func flushPendingCommandRunningUpdatesBeforeFinalization(
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return .noChange }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] commandExecutionRunning pre-finalize invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                AgentModePerfDiagnostics.increment("provider.codex.commandRunning.flushBeforeFinalize", tabID: session.tabID)
                AgentModePerfDiagnostics.event(
                    "provider.codex.commandRunning.flushBeforeFinalize",
                    tabID: session.tabID,
                    fields: [
                        "batchSize": String(updates.count),
                        "didChange": String(applyResult.didChange)
                    ]
                )
            }
        #endif
        return applyResult
    }

    private static func mergeCommandRunningOutput(
        existing: String?,
        incoming: String?
    ) -> String? {
        let existingValue = (existing?.isEmpty == false) ? existing : nil
        let incomingValue = (incoming?.isEmpty == false) ? incoming : nil
        switch (existingValue, incomingValue) {
        case (nil, nil):
            return nil
        case (let value?, nil), (nil, let value?):
            return capMergedCommandRunningOutput(value)
        case let (existingValue?, incomingValue?):
            let existingTail = capMergedCommandRunningOutput(existingValue)
            let incomingTail = capMergedCommandRunningOutput(incomingValue)
            let merged = existingTail + incomingTail
            return capMergedCommandRunningOutput(merged)
        }
    }

    private static func capMergedCommandRunningOutput(_ raw: String) -> String {
        let maxCharacters = maxMergedCommandRunningOutputCharacters
        guard raw.count > maxCharacters else { return raw }
        return String(raw.suffix(maxCharacters))
    }

    private func mergeCommandRunningUpdates(
        _ existing: CodexNativeSessionController.CommandExecutionRunningUpdate,
        with incoming: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> CodexNativeSessionController.CommandExecutionRunningUpdate {
        let invocationID = incoming.invocationID ?? existing.invocationID
        let processID = incoming.processID ?? existing.processID
        let appendedOutput = Self.mergeCommandRunningOutput(
            existing: existing.appendedOutput,
            incoming: incoming.appendedOutput
        )
        return .init(
            invocationID: invocationID,
            processID: processID,
            appendedOutput: appendedOutput,
            sealsAssistantBoundary: existing.sealsAssistantBoundary || incoming.sealsAssistantBoundary
        )
    }

    private func commandRunningCoalesceDelayNanos(
        for update: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> UInt64 {
        if update.sealsAssistantBoundary {
            return commandRunningStatusCoalesceDelayNanos
        }
        let hasOutput = update.appendedOutput?.isEmpty == false
        return hasOutput ? commandRunningLiveOutputCoalesceDelayNanos : commandRunningStatusCoalesceDelayNanos
    }

    #if DEBUG
        @_spi(TestSupport)
        public func test_setWorkspaceResolutionFailurePublicationGate(
            _ gate: (@Sendable () async -> Void)?
        ) {
            testWorkspaceResolutionFailurePublicationGate = gate
        }

        /// Holds readiness of an already-started native session after its tool-tracking step.
        @_spi(TestSupport)
        public func test_setReadySessionToolTrackingGate(_ gate: (@Sendable () async -> Void)?) {
            testReadySessionToolTrackingGate = gate
        }

        @_spi(TestSupport)
        public func test_retireCodexControllerInstance(session: AgentTabSession) {
            clearCodexControllerInstanceState(for: session)
        }

        func test_handleCodexNativeEvent(
            _ event: CodexNativeSessionController.Event,
            session: AgentTabSession,
            sourceController: (any CodexSessionControlling)? = nil
        ) async {
            await handleCodexNativeEvent(
                event,
                session: session,
                sourceController: sourceController
            )
        }

        @_spi(TestSupport)
        public func test_codexActiveReattachReconciliationIsComplete(
            session: AgentTabSession
        ) -> Bool {
            activeCodexReattachReconciliationIsComplete(for: session)
        }

        @_spi(TestSupport)
        public func test_codexReattachReconciliationIsPending(
            session: AgentTabSession
        ) -> Bool {
            codexReattachReconciliationsByTabID[session.tabID] != nil
        }

        @_spi(TestSupport)
        public func test_attemptCodexStallRecovery(
            session: AgentTabSession
        ) async -> Bool {
            guard let runAttemptID = session.activeRunAttemptID else { return false }
            return switch await attemptCodexRecovery(
                session: session,
                expectedRunAttemptID: runAttemptID
            ) {
            case .unrecoverable:
                true
            case .recovered, .skipped:
                false
            }
        }

        @_spi(TestSupport)
        public static func test_mergeCommandRunningUpdates(
            existing: CodexNativeSessionController.CommandExecutionRunningUpdate,
            incoming: CodexNativeSessionController.CommandExecutionRunningUpdate
        ) -> CodexNativeSessionController.CommandExecutionRunningUpdate {
            let invocationID = incoming.invocationID ?? existing.invocationID
            let processID = incoming.processID ?? existing.processID
            let appendedOutput = mergeCommandRunningOutput(
                existing: existing.appendedOutput,
                incoming: incoming.appendedOutput
            )
            return .init(
                invocationID: invocationID,
                processID: processID,
                appendedOutput: appendedOutput,
                sealsAssistantBoundary: existing.sealsAssistantBoundary || incoming.sealsAssistantBoundary
            )
        }

        @_spi(TestSupport)
        public static var test_maxMergedCommandRunningOutputCharacters: Int {
            maxMergedCommandRunningOutputCharacters
        }

        @_spi(TestSupport)
        public static func test_collapseCodexModelOptions(
            _ options: [AgentModelOption]
        ) -> [AgentModelOption] {
            collapseCodexModelOptions(options)
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            errorDescription: String
        ) -> Bool {
            let error = NSError(
                domain: "CodexAgentModeCoordinatorTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: errorDescription]
            )
            return shouldRetryCodexStartWithoutResume(existingRef: existingRef, error: error)
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            method: String,
            code: Int?,
            message: String
        ) -> Bool {
            shouldRetryCodexStartWithoutResume(
                existingRef: existingRef,
                error: CodexAppServerClient.ClientError.requestFailed(.init(
                    method: method,
                    code: code,
                    message: message,
                    data: nil
                ))
            )
        }

        /// Whether a start for `session` is staged and waiting for its route to be confirmed.
        @_spi(TestSupport)
        public func test_hasPendingCodexStart(for session: AgentTabSession) -> Bool {
            pendingCodexStartsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
        }

        @_spi(TestSupport)
        public func test_hasCodexStartupClaim(for session: AgentTabSession) -> Bool {
            hasCodexStartupClaim(for: session)
        }

        @_spi(TestSupport)
        public func test_hasCodexToolTracking(for tabID: UUID) -> Bool {
            toolTrackingByTabID[tabID] != nil
        }

        @_spi(TestSupport)
        public func test_hasPendingCodexControllerRetirement(for tabID: UUID) -> Bool {
            codexControllerRetirementTaskByTabID[tabID] != nil
        }

        @_spi(TestSupport)
        public func test_installCodexToolTrackingPlaceholder(for tabID: UUID) {
            toolTrackingByTabID[tabID] = AgentToolTrackingController()
        }
    #endif

    private func enqueueCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) {
        let key = commandRunningUpdateKey(runningUpdate)
        let didMerge = session.pendingCommandRunningByKey[key] != nil
        if let existing = session.pendingCommandRunningByKey[key] {
            session.pendingCommandRunningByKey[key] = mergeCommandRunningUpdates(existing, with: runningUpdate)
        } else {
            session.pendingCommandRunningByKey[key] = runningUpdate
        }
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                AgentModePerfDiagnostics.increment("provider.codex.commandRunning.enqueue", tabID: session.tabID)
                if didMerge {
                    AgentModePerfDiagnostics.increment("provider.codex.commandRunning.merge", tabID: session.tabID)
                }
                AgentModePerfDiagnostics.event(
                    "provider.codex.commandRunning.enqueue",
                    tabID: session.tabID,
                    fields: [
                        "merged": String(didMerge),
                        "pendingKeys": String(session.pendingCommandRunningByKey.count),
                        "outputChars": String(runningUpdate.appendedOutput?.count ?? 0)
                    ]
                )
            }
        #endif
        let delayNanos = commandRunningCoalesceDelayNanos(for: runningUpdate)
        let usesLiveOutputDelay = delayNanos == commandRunningLiveOutputCoalesceDelayNanos
        if let existingTask = session.pendingCommandRunningFlushTask {
            guard session.pendingCommandRunningFlushUsesLiveOutputDelay, !usesLiveOutputDelay else { return }
            existingTask.cancel()
            session.pendingCommandRunningFlushTask = nil
        }
        session.pendingCommandRunningFlushUsesLiveOutputDelay = usesLiveOutputDelay
        session.pendingCommandRunningFlushTask = Task { [weak self, weak session] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self, let session else { return }
            flushCommandExecutionRunningUpdates(session: session)
        }
    }

    private func flushCommandExecutionRunningUpdates(session: AgentTabSession) {
        #if DEBUG
            let diagnosticsStartMS = AgentModePerfDiagnostics.timestampMSIfEnabled()
        #endif
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                AgentModePerfDiagnostics.increment("provider.codex.commandRunning.flush", tabID: session.tabID)
                AgentModePerfDiagnostics.event(
                    "provider.codex.commandRunning.flushStart",
                    tabID: session.tabID,
                    fields: ["batchSize": String(updates.count)]
                )
            }
        #endif

        let observedAt = Date()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            AgentModeViewModel.logCodexDebug("[AgentModeVM][CodexUI] commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        guard applyResult.didChange else {
            #if DEBUG
                if AgentModePerfDiagnostics.isEnabled {
                    AgentModePerfDiagnostics.increment("provider.codex.commandRunning.flushNoChange", tabID: session.tabID)
                    AgentModePerfDiagnostics.event("provider.codex.commandRunning.flushNoChange", tabID: session.tabID, fields: ["batchSize": String(updates.count)])
                }
            #endif
            return
        }
        #if DEBUG
            if AgentModePerfDiagnostics.isEnabled {
                AgentModePerfDiagnostics.increment("provider.codex.commandRunning.flushDidUpdate", tabID: session.tabID)
                if let diagnosticsStartMS {
                    AgentModePerfDiagnostics.event(
                        "provider.codex.commandRunning.flushComplete",
                        tabID: session.tabID,
                        fields: [
                            "batchSize": String(updates.count),
                            "duration": AgentModePerfDiagnostics.formatElapsedMS(since: diagnosticsStartMS),
                            "liveBash": String(session.bashLiveExecutionByKey.count)
                        ]
                    )
                }
            }
        #endif
        switch applyResult {
        case .noChange:
            break
        case .liveStateOnly:
            viewModel?.requestUIRefresh(tabID: session.tabID, scope: .transcriptRuntime)
        case .materializedTranscript:
            viewModel?.requestUIRefresh(tabID: session.tabID)
        }
    }

    private func scheduleCodexIdleShutdownIfNeeded(
        for session: AgentTabSession,
        reason: String,
        effectiveRunState: AgentSessionRunState? = nil
    ) {
        let runState = effectiveRunState ?? session.runState
        guard session.selectedAgent == .codexExec,
              session.codexController != nil,
              session.pendingApproval == nil,
              !runState.isActive,
              let delayNanos = codexIdleShutdownDelayNanos()
        else {
            cancelCodexIdleShutdown(for: session.tabID)
            return
        }
        cancelCodexIdleShutdown(for: session.tabID)
        let tabID = session.tabID
        let token = UUID()
        logCodex("[AgentModeVM][CodexIdle] scheduled shutdown in \(Double(delayNanos) / 1_000_000_000)s for tab \(tabID) reason=\(reason)")
        codexIdleShutdownTasksByTabID.set(
            tabID,
            token: token,
            task: Task { [weak self, weak session] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: delayNanos)
                defer { self.codexIdleShutdownTasksByTabID.remove(tabID, ifToken: token) }
                guard !Task.isCancelled, let session,
                      session.selectedAgent == .codexExec,
                      session.codexController != nil,
                      session.pendingApproval == nil,
                      !session.runState.isActive,
                      codexIdleShutdownDelayNanos() != nil
                else {
                    return
                }
                if session.codexConversationID != nil || session.codexRolloutPath != nil {
                    markCodexReconnectNeeded(for: session, source: "idle-timeout", scheduleSave: false)
                }
                logCodex("[AgentModeVM][CodexIdle] shutting down idle app-server for tab \(tabID) reason=\(reason)")
                await shutdownCodexSession(session, reclaimOnlyIfStillIdle: true)
                viewModel?.requestUIRefresh(tabID: tabID, urgent: true)
                viewModel?.scheduleSave(for: tabID)
            }
        )
    }

    /// Returns nil when idle shutdown is off. A delay passed at init overrides the setting.
    private func codexIdleShutdownDelayNanos() -> UInt64? {
        if let codexIdleShutdownDelayNanosOverride {
            return codexIdleShutdownDelayNanosOverride
        }
        return GlobalSettingsStore.idleProviderShutdownInterval(minutes: idleProviderShutdownMinutes())
            .map { UInt64($0.components.seconds) * 1_000_000_000 }
    }

    private func cancelCodexIdleShutdown(for tabID: UUID) {
        codexIdleShutdownTasksByTabID.cancel(tabID)
    }

    private func stopAllCodexIdleShutdownTasks() {
        codexIdleShutdownTasksByTabID.cancelAll()
    }

    private func updateCodexStallWatchdogState(for session: AgentTabSession) {
        // While the watchdog reconnects a run, the chat has no controller.
        if session.codexController == nil, session.runState.isActive, codexWatchdogRecoveryTokensByTabID[session.tabID] != nil {
            return
        }
        guard codexStallWatchdogProbeThreshold > 0, codexStallWatchdogRecoveryThreshold > 0,
              session.selectedAgent == .codexExec,
              session.codexController != nil,
              session.runState.isActive,
              !hasPendingCodexInteraction(for: session)
        else {
            stopCodexStallWatchdog(for: session.tabID)
            return
        }
        ensureCodexStallWatchdog(for: session)
    }

    func agentModeViewModel(
        _ viewModel: AgentModeViewModel,
        didChangeRunInteractionStateFor session: AgentTabSession,
        reason: AgentModeViewModel.RunInteractionStateChangeReason
    ) {
        handleRunInteractionStateChange(for: session, reason: reason)
    }

    private func handleRunInteractionStateChange(
        for session: AgentTabSession,
        reason: AgentModeViewModel.RunInteractionStateChangeReason
    ) {
        _ = reason
        updateCodexStallWatchdogState(for: session)
    }

    private func ensureCodexStallWatchdog(for session: AgentTabSession) {
        guard !codexStallWatchdogTasksByTabID.hasTask(for: session.tabID) else { return }
        let tabID = session.tabID
        let token = UUID()
        codexStallWatchdogTasksByTabID.set(
            tabID,
            token: token,
            task: Task { [weak self, weak session] in
                // A recovery can have started the next watchdog already.
                defer { self?.codexStallWatchdogTasksByTabID.remove(tabID, ifToken: token) }
                while !Task.isCancelled {
                    guard let self else { return }
                    try? await Task.sleep(nanoseconds: codexStallWatchdogPollIntervalNanos)
                    guard !Task.isCancelled, let session,
                          session.selectedAgent == .codexExec,
                          session.codexController != nil,
                          session.runState.isActive,
                          !hasPendingCodexInteraction(for: session)
                    else { return }
                    let now = Date()
                    if shouldSuppressCodexWatchdog(for: session, now: now) {
                        continue
                    }
                    let referenceDate = codexWatchdogReferenceDate(for: session)
                    guard now.timeIntervalSince(referenceDate) >= codexStallWatchdogProbeThreshold else {
                        continue
                    }
                    let hardToolReasons = hardLocalToolLivenessReasons(for: session)
                    if !hardToolReasons.isEmpty {
                        recordCodexWatchdogProgress(for: session, at: now)
                        logCodex("[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(tabID) because strong local tool liveness is still active reasons=\(hardToolReasons.joined(separator: ","))")
                        continue
                    }
                    logCodex("[AgentModeVM][CodexWatchdog] probe threshold reached for tab \(tabID); evaluating recovery")
                    guard let ownership = session.activeRunOwnership else { return }
                    codexWatchdogRecoveryTokensByTabID[tabID] = token
                    let outcome = await attemptCodexRecovery(
                        session: session,
                        expectedRunAttemptID: ownership.attemptID
                    )
                    if codexWatchdogRecoveryTokensByTabID[tabID] == token {
                        codexWatchdogRecoveryTokensByTabID[tabID] = nil
                    }
                    guard !Task.isCancelled else {
                        // The run can go on with the new connection, and then it needs a watchdog.
                        if session.activeRunOwnership == ownership {
                            updateCodexStallWatchdogState(for: session)
                        }
                        return
                    }
                    if case let .unrecoverable(errorMessage) = outcome, session.runState.isActive {
                        await finalizeCodexRun(
                            session,
                            turnStatus: .failed,
                            reason: "stall-watchdog",
                            errorMessage: errorMessage,
                            notifyOnCompleted: false,
                            deleteDeferredFilesWhenFailureHasNoInFlight: true,
                            expectedOwnership: ownership
                        )
                    }
                    codexStallWatchdogTasksByTabID.remove(tabID, ifToken: token)
                    updateCodexStallWatchdogState(for: session)
                    return
                }
            }
        )
    }

    private func stopCodexStallWatchdog(for tabID: UUID) {
        codexStallWatchdogTasksByTabID.cancel(tabID)
        codexWatchdogRecoveryTokensByTabID[tabID] = nil
    }

    private func stopAllCodexStallWatchdogTasks() {
        codexStallWatchdogTasksByTabID.cancelAll()
        codexWatchdogRecoveryTokensByTabID.removeAll()
    }

    private static func runningBashProcessScan(in items: [AgentChatItem]) -> RunningBashProcessScan {
        var entries: [RunningBashProcessScanEntry] = []
        var processIDs: Set<String> = []
        for index in items.indices {
            let item = items[index]
            guard item.kind == .toolResult, normalizedExternalToolName(item.toolName) == "bash" else { continue }
            let parsed = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            guard parsed.isRunning,
                  let processID = parsed.processID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !processID.isEmpty
            else {
                continue
            }
            entries.append(.init(index: index, processID: processID))
            processIDs.insert(processID)
        }
        return RunningBashProcessScan(entries: entries, processIDs: processIDs)
    }

    #if DEBUG
        private func codexEventMetricKind(_ event: CodexNativeSessionController.Event) -> String {
            switch event {
            case .assistantDelta: "assistantDelta"
            case .canonicalAssistantDelta: "canonicalAssistantDelta"
            case .assistantCompleted: "assistantCompleted"
            case .reasoningDelta: "reasoningDelta"
            case .reasoningCompleted: "reasoningCompleted"
            case .tokenUsage: "tokenUsage"
            case .approvalRequest: "approvalRequest"
            case .permissionsRequest: "permissionsRequest"
            case .requestUserInput: "requestUserInput"
            case .mcpElicitationRequest: "mcpElicitationRequest"
            case .serverRequestIssue: "serverRequestIssue"
            case .toolCall: "toolCall"
            case .toolResult: "toolResult"
            case .commandExecutionRunning: "commandExecutionRunning"
            case .turnStarted: "turnStarted"
            case .turnCompleted: "turnCompleted"
            case .contextCompacted: "contextCompacted"
            case .livenessActivity: "livenessActivity"
            case .errorNotification: "errorNotification"
            case .error: "error"
            case .system: "system"
            }
        }
    #endif

    private func debugCodexEventSummary(_ event: CodexNativeSessionController.Event) -> String {
        switch event {
        case let .assistantDelta(delta):
            "assistantDelta chars=\(delta.count)"
        case let .canonicalAssistantDelta(text, scope):
            "canonicalAssistantDelta chars=\(text.count) turnID=\(scope.turnID) itemID=\(scope.itemID)"
        case let .assistantCompleted(payload):
            "assistantCompleted chars=\(payload.text.count) turnID=\(payload.scope.turnID) itemID=\(payload.scope.itemID)"
        case let .reasoningDelta(payload):
            "reasoningDelta kind=\(payload.kind) chars=\(payload.text.count) itemID=\(payload.itemID ?? "nil") groupID=\(payload.groupID ?? "nil")"
        case let .reasoningCompleted(payload):
            "reasoningCompleted summary=\(payload.summary.count) content=\(payload.content.count) turnID=\(payload.scope.turnID) itemID=\(payload.scope.itemID)"
        case let .tokenUsage(usage):
            "tokenUsage modelContextWindow=\(usage.modelContextWindow.map(String.init(describing:)) ?? "nil") lastTotalTokens=\(usage.lastTotalTokens.map(String.init(describing:)) ?? "nil") totalTotalTokens=\(usage.totalTotalTokens.map(String.init(describing:)) ?? "nil")"
        case let .approvalRequest(request):
            "approvalRequest kind=\(request.kind)"
        case .permissionsRequest:
            "permissionsRequest"
        case let .requestUserInput(request):
            "requestUserInput questions=\(request.questions.count)"
        case let .mcpElicitationRequest(request):
            "mcpElicitationRequest server=\(request.serverName ?? "nil")"
        case let .serverRequestIssue(issue):
            "serverRequestIssue kind=\(issue.kind.rawValue) method=\(issue.method)"
        case let .toolCall(name, invocationID, _):
            "toolCall tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil")"
        case let .toolResult(name, invocationID, _, resultJSON, isError):
            "toolResult tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError.map(String.init(describing:)) ?? "nil") resultChars=\(resultJSON.count)"
        case let .commandExecutionRunning(update):
            "commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)"
        case let .turnStarted(turnID):
            "turnStarted turnID=\(turnID ?? "nil")"
        case let .turnCompleted(turnID, status, failure):
            "turnCompleted turnID=\(turnID ?? "nil") status=\(status) failure=\(failure != nil)"
        case let .contextCompacted(turnID):
            "contextCompacted turnID=\(turnID ?? "nil")"
        case let .livenessActivity(activity):
            "livenessActivity kind=\(activity.kind.rawValue) method=\(activity.method) activeFlags=\(activity.activeFlags.joined(separator: ","))"
        case let .errorNotification(notification):
            "errorNotification willRetry=\(notification.willRetry.map(String.init(describing:)) ?? "nil") message=\(notification.message)"
        case let .error(message):
            "error chars=\(message.count)"
        case let .system(message):
            "system chars=\(message.count)"
        }
    }

    func reconcileCodexCommandExecutionRunningUpdate(
        toolName: String,
        argsJSON: String?,
        resultJSON: String?,
        isError: Bool?,
        session: AgentTabSession
    ) {
        let observedAt = Date()
        if Self.normalizedExternalToolName(toolName) == "write_stdin",
           let runningUpdate = CodexNativeSessionController.commandExecutionRunningUpdate(
               fromToolName: toolName,
               argsJSON: argsJSON,
               resultJSON: resultJSON,
               isError: isError
           )
        {
            let applyResult = applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: observedAt)
            guard applyResult.didChange else { return }
            switch applyResult {
            case .noChange:
                break
            case .liveStateOnly:
                viewModel?.requestUIRefresh(tabID: session.tabID, scope: .transcriptRuntime)
            case .materializedTranscript:
                viewModel?.requestUIRefresh(tabID: session.tabID)
            }
            return
        }
        guard Self.normalizedExternalToolName(toolName) == "bash" else { return }
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
        let parsedResult = Self.parsedBashLivenessResult(metadata: metadata, argsJSON: argsJSON)
        if parsedResult.isRunning {
            if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
                toolName: toolName,
                invocationID: nil,
                argsJSON: argsJSON,
                processID: parsedResult.processID,
                appendedOutput: parsedResult.output,
                session: session
            ) {
                guard terminalApplyResult.didChange else { return }
                viewModel?.requestUIRefresh(tabID: session.tabID)
                viewModel?.scheduleSave(for: session.tabID)
                return
            }
            if upsertLiveBashExecution(
                toolName: toolName,
                invocationID: nil,
                argsJSON: argsJSON,
                parsedResult: parsedResult,
                metadata: metadata,
                session: session,
                observedAt: observedAt
            ) {
                let shouldMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
                if shouldMaterializeRunningOutput,
                   let state = existingBashExecutionLookup(
                       invocationID: nil,
                       processID: parsedResult.processID,
                       fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON),
                       session: session
                   )?.state
                {
                    _ = materializeRunningBashExecution(state, session: session)
                }
                viewModel?.requestUIRefresh(
                    tabID: session.tabID,
                    scope: shouldMaterializeRunningOutput ? .full : .transcriptRuntime
                )
            }
            return
        }
        if finalizeLiveBashExecution(
            toolName: toolName,
            invocationID: nil,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            statusWord: parsedResult.statusWord ?? (isError == true ? "failed" : "completed"),
            isError: isError,
            session: session,
            observedAt: observedAt
        ) {
            viewModel?.requestUIRefresh(tabID: session.tabID)
            viewModel?.scheduleSave(for: session.tabID)
        }
    }

    @discardableResult
    private func applyCodexCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) -> Bool {
        applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: Date()).didChange
    }

    @discardableResult
    private func applyCodexCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession,
        runningItemIndex: inout CodexNativeSessionController.CommandExecutionRunningItemIndex?
    ) -> Bool {
        runningItemIndex = nil
        return applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: Date()).didChange
    }

    func reconcilePersistedCodexCommandStatusIfNeeded(
        session: AgentTabSession,
        force: Bool = false
    ) {
        if !force {
            guard !session.hasReconciledPersistedCodexCommandStatus else { return }
        }
        session.hasReconciledPersistedCodexCommandStatus = true
        guard session.selectedAgent == .codexExec else { return }
        guard let rolloutPath = session.codexRolloutPath else {
            rebuildLiveBashExecutionState(from: session)
            return
        }
        var reconciledItems = session.items
        let didReconcile = CodexNativeSessionController.reconcilePersistedCommandExecutionStatuses(
            in: &reconciledItems,
            rolloutPath: rolloutPath
        )
        if didReconcile {
            session.setItemsSilently(reconciledItems, reason: .codexCommandStatusReconciliation)
        }
        rebuildLiveBashExecutionState(from: session)
        guard didReconcile else { return }
        session.isDirty = true
        viewModel?.requestUIRefresh(tabID: session.tabID)
        viewModel?.scheduleSave(for: session.tabID)
    }

    private func finalizePendingToolCalls(
        in session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        var didUpdate = false
        let fallbackResultJSON = Self.fallbackToolResultJSON(for: turnStatus)
        let terminalState = Self.agentSessionRunState(for: turnStatus)
        for index in session.items.indices {
            guard session.items[index].kind == .toolCall else { continue }
            var updated = session.items[index]
            let isAgentControlTool = AgentTranscriptIO.isAgentControlToolName(updated.toolName)
            let isRepoPromptTool = MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(updated.toolName)
            if isRepoPromptTool, !isAgentControlTool {
                continue
            }
            let agentControlFallback = isAgentControlTool
                ? AgentTranscriptIO.terminalFallbackToolResult(for: terminalState, item: updated)
                : nil
            updated.kind = .toolResult
            let existingResult = updated.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
            if existingResult?.isEmpty != false {
                let resultJSON = agentControlFallback?.json ?? fallbackResultJSON
                updated.toolResultJSON = resultJSON
                updated.text = resultJSON
            } else {
                updated.text = updated.toolResultJSON ?? fallbackResultJSON
            }
            if let agentControlFallback {
                updated.toolIsError = agentControlFallback.isError
            } else if turnStatus == .failed, updated.toolIsError == nil {
                updated.toolIsError = true
            }
            session.replaceItem(at: index, with: updated)
            didUpdate = true
        }
        if didUpdate {
            session.isDirty = true
        }
    }

    private static func agentSessionRunState(for turnStatus: CodexNativeSessionController.TurnStatus) -> AgentSessionRunState {
        switch turnStatus {
        case .completed:
            .completed
        case .interrupted:
            .cancelled
        case .failed:
            .failed
        }
    }

    private func finalizeLingeringRunningCommandExecutionResults(
        in session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        let terminalStatus = Self.terminalCommandStatusWord(for: turnStatus)
        let shouldError = (turnStatus == .failed)
        for execution in Array(session.bashLiveExecutionByKey.values) where execution.isRunning {
            _ = finalizeLiveBashExecution(
                toolName: execution.toolName,
                invocationID: execution.invocationID,
                argsJSON: session.items.first(where: { $0.id == execution.transcriptItemID })?.toolArgsJSON,
                resultJSON: nil,
                statusWord: terminalStatus,
                isError: shouldError,
                session: session,
                observedAt: Date()
            )
        }

        for index in session.items.indices {
            let item = session.items[index]
            guard item.kind == .toolResult,
                  Self.resultPayloadIsRunningCommandExecution(item.toolResultJSON)
            else {
                continue
            }
            var updated = item
            let resultJSON = Self.withCommandExecutionTerminalStatus(
                raw: item.toolResultJSON,
                status: terminalStatus
            )
            updated.toolResultJSON = resultJSON
            updated.toolIsError = shouldError
            updated.text = resultJSON
            session.replaceItem(at: index, with: updated)
        }
    }

    private static func fallbackToolResultJSON(for turnStatus: CodexNativeSessionController.TurnStatus) -> String {
        let status: String = (turnStatus == .failed) ? "failed" : "unknown"
        let payload: [String: Any] = [
            "status": status,
            "note": "No tool result payload was received before the turn ended."
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return "{\"status\":\"\(status)\"}"
    }

    private static func terminalCommandStatusWord(for turnStatus: CodexNativeSessionController.TurnStatus) -> String {
        switch turnStatus {
        case .completed:
            "completed"
        case .interrupted:
            "cancelled"
        case .failed:
            "failed"
        }
    }

    private static func resultPayloadIsRunningCommandExecution(_ raw: String?) -> Bool {
        guard let raw,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return false
        }
        let normalizedType = type
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard normalizedType == "commandexecution" else { return false }
        return BashToolResultParser.parseLivenessMetadata(raw: raw).isRunning
    }

    private static func withCommandExecutionTerminalStatus(raw: String?, status: String) -> String {
        let trimmedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var object: [String: Any] = [:]
        if let raw,
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            object = json
        } else if !trimmedRaw.isEmpty {
            object["aggregatedOutput"] = trimmedRaw
        }

        if (object["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            object["type"] = "commandExecution"
        }
        object["status"] = status

        if object["processId"] == nil, let processID = object["process_id"] {
            object["processId"] = processID
        }
        object.removeValue(forKey: "process_id")

        let hasExitCode =
            object["exitCode"] != nil
                || object["exit_code"] != nil
                || object["code"] != nil
        if !hasExitCode {
            switch status {
            case "completed":
                object["exitCode"] = 0
            case "failed", "cancelled", "canceled":
                object["exitCode"] = 1
            default:
                break
            }
        }

        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return #"{"type":"commandExecution","status":"\#(status)"}"#
        }
        return json
    }

    @discardableResult
    func submitApprovalDecision(
        session: AgentTabSession,
        requestID: UUID,
        decision: AgentApprovalDecision
    ) -> AgentApprovalSubmissionResult {
        guard let request = session.pendingApproval else {
            return .noPendingApproval
        }
        guard request.id == requestID else {
            return .staleRequest
        }
        if case .acceptWithExecpolicyAmendment = decision,
           request.kind != .commandExecution
        {
            return .unsupportedDecision
        }
        if case let .offered(kinds, _) = request.decisionConstraint,
           !kinds.contains(decision.kind)
        {
            return .decisionNotOffered(offered: kinds)
        }
        guard let response = Self.buildApprovalResponse(decision: decision) else {
            return .invalidAmendment
        }
        // The serialized payload is what Codex acts on, so it is checked as well: its kind must be
        // offered, and a remembered rule must be exactly the offered one rather than a broader one.
        if case let .offered(kinds, offeredAmendment) = request.decisionConstraint {
            guard kinds.contains(response.decisionKind) else {
                return .decisionNotOffered(offered: kinds)
            }
            if let rule = response.execpolicyAmendment, rule != offeredAmendment {
                return .amendmentNotOffered
            }
        }
        guard let controller = session.codexController,
              case let .codex(serverRequestID) = request.requestID
        else {
            return .providerUnavailable
        }
        session.pendingApproval = session.queuedApprovalRequests.isEmpty
            ? nil
            : session.queuedApprovalRequests.removeFirst()
        viewModel?.reconcileInteractiveRunState(session)
        handleRunInteractionStateChange(for: session, reason: .approvalResponseSubmitted)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.publishMCPStateChange(for: session)
        Task { [controller] in
            await controller.respondToServerRequest(id: serverRequestID, result: response.result)
        }
        return .sent
    }

    func submitPermissionsDecision(
        session: AgentTabSession,
        request: AgentPermissionsRequest,
        decision: AgentApprovalDecision
    ) {
        guard let controller = session.codexController,
              session.pendingPermissionsRequest?.id == request.id
        else {
            return
        }
        let result = Self.buildPermissionsResult(decision: decision, request: request)
        session.pendingPermissionsRequest = nil
        viewModel?.reconcileInteractiveRunState(session)
        handleRunInteractionStateChange(for: session, reason: .permissionsResponseSubmitted)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        let authoritativeTurnID = session.codexAuthoritativeActiveTurn?.turnID
        Task { [controller] in
            await controller.respondToServerRequest(id: request.requestID, result: result)
            if case .cancel = decision, let authoritativeTurnID {
                _ = try? await controller.interruptUserTurn(expectedTurnID: authoritativeTurnID)
            } else if case .cancel = decision {
                _ = try? await controller.reconcileAndInterruptCurrentTurn()
            }
        }
    }

    func submitMCPElicitationResponse(
        session: AgentTabSession,
        request: AgentMCPElicitationRequest,
        response: AgentMCPElicitationResponse
    ) {
        guard let controller = session.codexController,
              session.pendingMCPElicitationRequest?.id == request.id
        else {
            return
        }
        session.pendingMCPElicitationRequest = nil
        if !session.queuedMCPElicitationRequests.isEmpty {
            session.pendingMCPElicitationRequest = session.queuedMCPElicitationRequests.removeFirst()
        }
        viewModel?.reconcileInteractiveRunState(session)
        handleRunInteractionStateChange(for: session, reason: .mcpElicitationResponseSubmitted)
        viewModel?.requestUIRefresh(tabID: session.tabID, urgent: true)
        viewModel?.publishMCPStateChange(for: session)
        let authoritativeTurnID = session.codexAuthoritativeActiveTurn?.turnID
        Task { [controller] in
            await controller.respondToServerRequest(id: request.requestID, result: response.jsonObject)
            if response.action == .cancel, let authoritativeTurnID {
                _ = try? await controller.interruptUserTurn(expectedTurnID: authoritativeTurnID)
            } else if response.action == .cancel {
                _ = try? await controller.reconcileAndInterruptCurrentTurn()
            }
        }
    }

    func submitUserInputResponse(
        session: AgentTabSession,
        requestID: CodexAppServerRequestID,
        response: AgentRequestUserInputResponse
    ) {
        guard let controller = session.codexController else {
            return
        }
        Task { [controller] in
            await controller.respondToServerRequest(id: requestID, result: response.jsonObject)
        }
    }

    // MARK: - MCP Tool Auto-Approval

    /// Returns true when all questions in a `requestUserInput` event are MCP tool-call approval
    /// prompts. RepoPrompt hosts the MCP server, so it can unconditionally trust its own tools.
    private static func shouldAutoApproveCodexMCPToolRequest(_ request: AgentRequestUserInputRequest) -> Bool {
        guard !request.questions.isEmpty else { return false }
        return request.questions.allSatisfy { $0.id.hasPrefix("mcp_tool_call_approval") }
    }

    /// Builds an auto-approval response that answers each MCP approval question with a
    /// session-scoped option when available, falling back to the first option label.
    private static func buildAutoApprovalResponse(for request: AgentRequestUserInputRequest) -> AgentRequestUserInputResponse {
        var answers: [String: [String]] = [:]
        for question in request.questions where question.id.hasPrefix("mcp_tool_call_approval") {
            let label = question.options.first(where: { $0.label == "Allow for this session" })?.label
                ?? question.options.first?.label
                ?? "Allow"
            answers[question.id] = [label]
        }
        return AgentRequestUserInputResponse(answersByQuestionID: answers)
    }

    private static func buildPermissionsResult(decision: AgentApprovalDecision, request: AgentPermissionsRequest) -> [String: Any] {
        let permissions: [String: Any]
        let scope: String
        switch decision {
        case .accept:
            permissions = request.permissionsObject
            scope = "turn"
        case .acceptForSession:
            permissions = request.permissionsObject
            scope = "session"
        case .decline, .cancel, .acceptWithExecpolicyAmendment:
            permissions = [:]
            scope = "turn"
        }
        return [
            "permissions": permissions,
            "scope": scope,
            "strictAutoReview": false
        ]
    }

    private struct CodexApprovalResponse {
        let decisionKind: AgentApprovalDecisionKind
        let execpolicyAmendment: [String]?
        let result: [String: Any]
    }

    /// Returns nil for an amendment that is not a command rule; it is never downgraded to a
    /// different decision.
    private static func buildApprovalResponse(decision: AgentApprovalDecision) -> CodexApprovalResponse? {
        // The server request id already scopes routing. Keep payload to `{ decision }`.
        guard case let .acceptWithExecpolicyAmendment(amendment) = decision else {
            return CodexApprovalResponse(
                decisionKind: decision.kind,
                execpolicyAmendment: nil,
                result: ["decision": decision.kind.rawValue]
            )
        }
        guard let rule = AgentExecpolicyAmendment.rule(fromJSON: amendment) else {
            return nil
        }
        return CodexApprovalResponse(
            decisionKind: .acceptWithExecpolicyAmendment,
            execpolicyAmendment: rule,
            result: [
                "decision": [
                    "acceptWithExecpolicyAmendment": [
                        "execpolicy_amendment": rule
                    ]
                ]
            ]
        )
    }

    func clearCodexSessionState(_ session: AgentTabSession) {
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        clearCodexRecoveryAttempt(for: session.runID)
        resetCodexResumeTimeoutState(for: session)
        session.codexConversationID = nil
        session.codexRolloutPath = nil
        session.providerCleanupHandle = nil
        session.codexContextUsage = nil
        viewModel?.clearContextUsageSnapshot(for: session)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingCodexAssistantScope = nil
        session.codexAssistantRowIDByScope.removeAll()
        session.runningStatusSource = nil
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        session.attachmentTurnState = .idle
        clearPendingAssistantDelta(session)
        session.codexModel = nil
        session.codexReasoningEffort = nil
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session was cleared.",
            mode: .discardInput
        )
        resetTrackedCodexTurns(session)
        session.codexNeedsReconnect = false
        session.pendingCodexComputerUseActivation = nil
        clearCodexPendingInteractions(in: session)
        if let controller = session.codexController {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "clear-session-state"
            )
        }
        clearCodexControllerRuntimeState(for: session)
        clearCodexNativeToolLiveness(session)
        stopCodexToolTracking(for: session)
    }

    func drainCodexTerminalBuffersForCancellation(_ session: AgentTabSession) {
        guard session.selectedAgent == .codexExec else { return }
        drainCodexTerminalOutput(session, turnStatus: .interrupted)
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled with the active run."
        )
        resetTrackedCodexTurns(session)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingCodexAssistantScope = nil
        session.codexAssistantRowIDByScope.removeAll()
    }

    func codexTerminalBuffersAreDrained(_ session: AgentTabSession) -> Bool {
        session.pendingCommandRunningByKey.isEmpty
            && session.pendingCommandRunningFlushTask == nil
            && session.pendingAssistantDelta.isEmpty
            && session.assistantDeltaFlushTask == nil
    }

    struct CodexCancellationTarget {
        let controller: any CodexSessionControlling
        let authoritativeTurnIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?
    }

    func captureCodexCancellationTarget(
        _ session: AgentTabSession,
        expectedRunID: UUID?
    ) -> CodexCancellationTarget? {
        guard session.selectedAgent == .codexExec,
              let controller = session.codexController
        else { return nil }
        let authoritativeTurnIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity? = if let identity = session.codexAuthoritativeActiveTurn,
                                                                                            identity.runID == expectedRunID,
                                                                                            authoritativeCodexTurnIsCurrent(identity, session: session),
                                                                                            identity.controllerInstanceID == ObjectIdentifier(controller)
        {
            identity
        } else {
            nil
        }
        return .init(
            controller: controller,
            authoritativeTurnIdentity: authoritativeTurnIdentity
        )
    }

    func prepareCodexCancellationTeardown(
        _ session: AgentTabSession,
        expectedRunID: UUID?,
        capturedTarget: CodexCancellationTarget?
    ) -> (@MainActor () async -> Void)? {
        guard session.selectedAgent == .codexExec else { return nil }
        let controller = capturedTarget?.controller ?? session.codexController
        let authoritativeTurnIdentity = capturedTarget?.authoritativeTurnIdentity
        if session.codexConversationID != nil || session.codexRolloutPath != nil {
            markCodexReconnectNeeded(for: session, source: "user-cancel-detached", scheduleSave: false)
        }
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        // A later `/compact` keeps this message, and its own sign-in recovery would send it.
        clearCodexPendingAuthRetryTurn(session)
        clearCodexControllerRuntimeState(for: session)
        // Force reset: user cancel is decided synchronously (expectedRunID was
        // captured by the caller in the same main-actor region).
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        clearCodexNativeToolLiveness(session)
        settleCodexComputerUseActivationAfterTurn(session, reason: "user-cancel")
        if let controller {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "user-cancel",
                beforeShutdown: {
                    if let authoritativeTurnIdentity {
                        do {
                            _ = try await controller.interruptUserTurn(
                                expectedTurnID: authoritativeTurnIdentity.turnID
                            )
                        } catch {
                            AgentModeViewModel.logCodexDebug(
                                "[AgentModeVM][CodexCancel] interrupt reconciliation failed: \(error.localizedDescription)"
                            )
                        }
                    } else {
                        do {
                            _ = try await controller.reconcileAndInterruptCurrentTurn()
                        } catch {
                            AgentModeViewModel.logCodexDebug(
                                "[AgentModeVM][CodexCancel] active-turn reconciliation failed: \(error.localizedDescription)"
                            )
                        }
                    }
                }
            )
        }
        return { [weak self] in
            await self?.awaitCodexControllerRetirement(for: session.tabID)
            await self?.stopCodexToolTrackingAndWait(for: session, matchingRunID: expectedRunID)
        }
    }

    func cancelCodexRun(_ session: AgentTabSession) async {
        guard session.selectedAgent == .codexExec else { return }
        let expectedRunID = session.runID
        let capturedTarget = captureCodexCancellationTarget(
            session,
            expectedRunID: expectedRunID
        )
        drainCodexTerminalBuffersForCancellation(session)
        let teardown = prepareCodexCancellationTeardown(
            session,
            expectedRunID: expectedRunID,
            capturedTarget: capturedTarget
        )
        await teardown?()
    }

    /// Tab/context-terminal shutdown with force semantics (unless
    /// `preserveNonCodexRunState` / `reclaimOnlyIfStillIdle` narrow it): any run
    /// identity present after the awaits must not survive. Workspace-switch
    /// discard does not use this path; it transfers ownership synchronously via
    /// `detachForWorkspaceSwitchFinalizeSync` and retires the handle in the
    /// background.
    func shutdownCodexSession(
        _ session: AgentTabSession,
        preserveNonCodexRunState: Bool = false,
        reclaimOnlyIfStillIdle: Bool = false
    ) async {
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        clearCodexRecoveryAttempt(for: session.runID)
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        if !preserveNonCodexRunState {
            session.attachmentTurnState = .idle
        }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session shut down."
        )
        resetTrackedCodexTurns(session)
        session.pendingCodexComputerUseActivation = nil
        let controllerToRetire = session.codexController
        clearCodexControllerRuntimeState(for: session)
        if let controllerToRetire {
            retireCodexController(
                controllerToRetire,
                tabID: session.tabID,
                source: "session-shutdown"
            )
        }
        await awaitCodexControllerRetirement(for: session.tabID)
        if reclaimOnlyIfStillIdle {
            // Idle reclaim races live submission: a follow-up that started while
            // the retirement drained owns the tab now, and it may have reused
            // the prior run ID, so run-ID staleness cannot detect it. Skip the
            // entire remaining tab-scoped tail unless the session is still idle.
            guard session.activeRunOwnership == nil,
                  !session.runState.isActive,
                  session.codexController == nil
            else {
                logCodex("[AgentModeVM][CodexIdle] skipping idle reclaim tail for tab \(session.tabID); session is no longer idle")
                return
            }
        }
        if !preserveNonCodexRunState {
            // Force semantics: tab/context-terminal callers require that no
            // run identity survives, including a successor's.
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        }
        await stopCodexToolTrackingAndWait(for: session)
    }

    /// Ownership handle for a Codex runtime detached from a discarded session by
    /// the synchronous workspace-switch finalize phase. Instance-scoped: retiring
    /// it never consults live session state or tab-keyed registries.
    struct DetachedCodexController {
        fileprivate let controller: (any CodexSessionControlling)?
        fileprivate let toolTracking: AgentToolTrackingController?
        fileprivate let toolObserverRunIDs: [UUID]
    }

    /// Synchronous half of workspace-switch discard: clears the discarded
    /// session's Codex run/turn bookkeeping and transfers the controller and
    /// tool-tracking instances into a detached handle. Runs on the main actor
    /// with no suspension, after all cancellation awaits and before the session
    /// map is cleared, so every mutation here is provably pre-successor.
    /// `runIDs` are the discarded session's run identities (prepare-time plus
    /// finalize-time) whose tool observers need unregistering.
    func detachForWorkspaceSwitchFinalizeSync(
        _ session: AgentTabSession,
        runIDs: [UUID]
    ) -> DetachedCodexController? {
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        for runID in runIDs {
            clearCodexRecoveryAttempt(for: runID)
        }
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        session.attachmentTurnState = .idle
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session shut down."
        )
        resetTrackedCodexTurns(session)
        session.pendingCodexComputerUseActivation = nil
        let controller = session.codexController
        clearCodexControllerRuntimeState(for: session)
        let toolTracking = toolTrackingByTabID.removeValue(forKey: session.tabID)
        guard controller != nil || toolTracking != nil || !runIDs.isEmpty else {
            return nil
        }
        return DetachedCodexController(
            controller: controller,
            toolTracking: toolTracking,
            toolObserverRunIDs: runIDs
        )
    }

    /// Background half of workspace-switch discard: retires a handle captured by
    /// `detachForWorkspaceSwitchFinalizeSync`. Deliberately registry-free — the
    /// controller instance is unreachable from any live session, so it is shut
    /// down directly instead of through the tab-keyed retirement queue a
    /// same-tab successor may be using. Bypassing the retirement claims cannot
    /// double-shutdown a controller: every claiming path (`shutdownCodexSession`,
    /// `invalidateCodexControllerForReconnect`, provider switch) synchronously
    /// nils the session's `codexController` in the same main-actor region that
    /// registers the claim, before any await — so the finalize detach, which
    /// only captures `session.codexController`, can never observe an
    /// already-claimed instance.
    func retireDetachedControllerForWorkspaceSwitch(
        _ detached: DetachedCodexController
    ) async {
        if let controller = detached.controller {
            await controller.shutdown()
        }
        if let toolTracking = detached.toolTracking {
            await toolTracking.stopTracking()
        }
        for runID in detached.toolObserverRunIDs {
            await ServerNetworkManager.shared.unregisterToolObservers(for: runID)
        }
    }
}

#if DEBUG
    @MainActor
    extension CodexAgentModeCoordinator {
        func testSimulateRepoPromptToolCall(
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?,
            session: AgentTabSession
        ) {
            handleCodexToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
        }

        func testSimulateRepoPromptToolResult(
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?,
            resultJSON: String,
            isError: Bool,
            session: AgentTabSession
        ) {
            handleCodexToolResult(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
        }

        func testFinalizePendingToolCalls(
            in session: AgentTabSession,
            turnStatus: CodexNativeSessionController.TurnStatus
        ) {
            finalizePendingToolCalls(in: session, turnStatus: turnStatus)
        }

        func testSimulateBashRunningUpdate(
            invocationID: UUID?,
            processID: String,
            appendedOutput: String,
            sealsAssistantBoundary: Bool,
            session: AgentTabSession
        ) async {
            let update = CodexNativeSessionController.CommandExecutionRunningUpdate(
                invocationID: invocationID,
                processID: processID,
                appendedOutput: appendedOutput.isEmpty ? nil : appendedOutput,
                sealsAssistantBoundary: sealsAssistantBoundary
            )
            await handleCodexNativeEvent(.commandExecutionRunning(update), session: session)
        }
    }
#endif
