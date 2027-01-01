import Combine
import Foundation

// MARK: - Agent Tab Session

/// Per-tab session state for agent mode.
///
/// Extracted from `AgentModeViewModel` nesting so Agent Mode runtime contracts can
/// name the session type without the view-model namespace. This remains the single
/// session authority; `AgentModeViewModel.TabSession` is a source-compatibility
/// alias to exactly this class.
@MainActor
final class AgentTabSession: ObservableObject {
    let tabID: UUID
    private var suppressSourceItemsChanged = false

    /// Canonical runtime source-item suffix. Coordinators and tests mutate this list,
    /// but it only retains the mutable full-detail working turns; older compacted
    /// history lives in `transcript` and should not be rehydrated back into this array.
    @Published var items: [AgentChatItem] = [] {
        didSet {
            guard !suppressSourceItemsChanged else { return }
            repairStoredSourceItemsIfNeeded(diagnosticContext: "items.didSet")
            rebuildSourceItemDerivedState()
            onSourceItemsChanged?(self, .structural)
        }
    }

    var transcript: AgentTranscript = .empty
    var baseTranscriptProjection: AgentTranscriptProjection = .empty
    var fullTranscriptProjection: AgentTranscriptProjection = .empty
    var workingTranscriptProjection: AgentTranscriptProjection = .empty
    var transcriptProjection: AgentTranscriptProjection = .empty
    var turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:]
    var archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot = .empty
    var isCompressedHistoryRevealed: Bool = false
    var isTranscriptWindowExpanded: Bool = false
    var transcriptProjectionProtection: AgentTranscriptProjectionProtection = .none
    var transcriptCanonicalVisibleRowCount: Int = 0
    var transcriptProjectionCounts: AgentTranscriptProjectionCounts = .zero
    var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot = .init()
    var transcriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot = .empty
    var ephemeralToolResultPayloadByItemID: [UUID: String] = [:]
    var ephemeralToolResultPayloadRevisionByItemID: [UUID: Int] = [:]
    private(set) var liveItemIDs: Set<UUID> = []
    private var toolCorrelationIndexes = ToolCorrelationIndexes()
    private var nextEphemeralToolResultPayloadRevision: Int = 1
    var rawToolResultPayloadRenderRevisionByItemID: [UUID: Int] = [:]
    var onSourceItemsChanged: ((AgentTabSession, AgentModeViewModel.SourceItemsMutation) -> Void)?
    var onRunStateChanged: ((AgentTabSession) -> Void)?
    #if DEBUG
        private(set) var test_incrementalRetentionCompactionCount = 0
    #endif

    /// Run state
    @Published var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            onRunStateChanged?(self)
        }
    }

    @Published var runningStatusText: String? = nil
    var activeAgentRunStartedAt: Date?

    struct DeferredActiveAgentRunTimerRollback {
        let originalStartedAt: Date?
    }

    var deferredActiveAgentRunTimerRollback: DeferredActiveAgentRunTimerRollback?

    enum RunningStatusSource: Equatable {
        case transport
        case reasoning
        case reconnect
    }

    struct CodexReasoningSegmentState {
        var summaryMarkdown: String = ""
        var bodyMarkdown: String = ""
        var transcriptItemID: UUID?
        var statusTitle: String?
    }

    struct AgentTurnRuntimeAnchor: Equatable {
        let userItemID: UUID
        let userSequenceIndex: Int
        let startedAt: Date
    }

    var runningStatusSource: RunningStatusSource?
    var nativeControlProgressID: UUID?
    var claudeReasoningStatusBuffer: String = ""
    var claudeReasoningStatusPendingText: String?
    var claudeReasoningStatusFlushTask: Task<Void, Never>?
    var codexReasoningSegmentsByKey: [String: CodexReasoningSegmentState] = [:]
    var pendingTurnRuntimeAnchors: [AgentTurnRuntimeAnchor] = []
    var agentMessageRuntimeFootersByItemID: [UUID: AgentMessageRuntimeFooter] = [:]

    /// Tracks whether this session already contains a real user turn.
    /// Provider selection may still remain temporarily editable for a handoff destination
    /// until its first destination-side send succeeds.
    var hasSentFirstMessage: Bool = false

    var deservesProviderVisibleBranchSwitchNote: Bool {
        runState.isActive || providerSessionID != nil || !items.isEmpty || hasSentFirstMessage
    }

    /// Ephemeral location intent for a new manual thread. It is consumed on first send
    /// and intentionally never persisted as session state.
    var pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation = .local
    var composerSubmissionToken = UUID()
    var activeComposerSubmitAttempt: AgentComposerSubmitAttempt?
    var isComposerSubmissionInFlight: Bool {
        activeComposerSubmitAttempt != nil
    }

    /// A first send from this tab, which has no chat, while the new chat's worktree is prepared.
    struct FirstWorktreeSend {
        let attemptID: UUID
        let input: AgentModeViewModel.PendingUserTurnState
        let workflowMutationGeneration: UInt64
        /// The new chat, once it holds copies of `input`.
        var destination: Destination?

        struct Destination {
            weak var session: AgentTabSession?
            let binding: AgentPersistentSessionBindingIdentity?
            let workflowMutationGeneration: UInt64
        }
    }

    /// Set until the send ends or its input is returned to this tab. A send that finds it gone has nothing
    /// left to clean up in the new chat. A send that lost its claim while this is still set couldn't return
    /// its input, and cleans up as after any other refusal.
    var firstWorktreeSend: FirstWorktreeSend?

    var isPreparingInitialWorktree: Bool = false
    var isChangingExecutionLocation: Bool = false
    var worktreeBindingTransitionInProgress: Bool = false

    // Wait/question state
    @Published var waitingPrompt: String? = nil
    @Published var pendingAskUser: AgentAskUserPendingState? = nil
    @Published var pendingUserInputRequest: AgentRequestUserInputRequest? = nil
    @Published var pendingApproval: AgentApprovalRequest? = nil
    @Published var pendingCodexHookReview: AgentCodexHookReviewRequest? = nil
    var codexHookReviewContinuation: CheckedContinuation<Void, Error>?
    var codexHookGateCoalescedContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    var codexHookGateGeneration: UInt64 = 0
    var codexHookGateAttemptToken: UUID?
    var codexHookGateDispatchOwnerToken: UUID?
    var codexHookGateInventoryFingerprint: String?
    @Published var codexHookGateAudit: AgentCodexHookGateAudit?
    var codexHookGateBindingMemo: CodexHookGateBindingIdentity?
    var codexHookGateActiveBinding: CodexHookGateBindingIdentity?
    @Published var pendingPermissionsRequest: AgentPermissionsRequest? = nil
    @Published var pendingMCPElicitationRequest: AgentMCPElicitationRequest? = nil
    @Published var pendingApplyEditsReview: PendingApplyEditsReview? = nil
    @Published var pendingWorktreeMergeReview: PendingWorktreeMergeReview? = nil
    var queuedUserInputRequests: [AgentRequestUserInputRequest] = []
    var queuedMCPElicitationRequests: [AgentMCPElicitationRequest] = []
    var queuedApprovalRequests: [AgentApprovalRequest] = []
    var transcriptViewportState: AgentTranscriptViewportState = .liveBottom
    var transcriptAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState = .armed
    var askUserContinuation: CheckedContinuation<AgentAskUserResponse, Error>?
    var askUserTimeoutTask: Task<Void, Never>?
    var pendingAskUserTimeoutGeneration: UInt64 = 0
    var hasPendingQuestionUI: Bool {
        pendingAskUser != nil || pendingUserInputRequest != nil || pendingMCPElicitationRequest != nil
    }

    var applyEditsApprovalSubscriptionID: UUID?
    var applyEditsApprovalSubscriptionTask: Task<Void, Never>?
    var worktreeMergeReviewContinuation: CheckedContinuation<WorktreeMergeReviewDecision, Never>?
    var worktreeMergeReviewTimeoutTask: Task<Void, Never>?
    var mcpControlContext: AgentModeViewModel.AgentMCPControlContext?
    var mcpStateObservationCancellable: AnyCancellable?
    var mcpControlCleanupTask: Task<Void, Never>?
    var mcpControlActivationGeneration: UInt64 = 0
    /// The MCP epoch preparation in flight for this session. Preparations run one at a time, so
    /// a start never prepares against a context the store has already moved past.
    var mcpEpochPreparation: Task<Void, Never>?
    #if DEBUG
        var test_mcpEpochPreparationWaiterCount = 0
    #endif

    /// Frees the preparation slot only while it still holds `preparation`, so a finished
    /// preparation never clears the slot of the one that replaced it.
    func clearMCPEpochPreparation(ifCurrent preparation: Task<Void, Never>) {
        if mcpEpochPreparation == preparation {
            mcpEpochPreparation = nil
        }
    }

    var mcpFollowUpRunPendingUpdatedAt: Date?
    var mcpFollowUpRunPending: Bool = false {
        didSet {
            if oldValue != mcpFollowUpRunPending {
                mcpFollowUpRunPendingUpdatedAt = Date()
            }
            if !mcpFollowUpRunPending {
                mcpPendingStartOwner = nil
            }
        }
    }

    /// The MCP start still preparing its submission under `mcpFollowUpRunPending`, such as an
    /// `agent_run start` configuring and binding the session before it dispatches. While it is set,
    /// the flag stands for live work however old it is; it is released by that start, by the
    /// submission's startup ticket taking over, or by the flag dropping.
    var mcpPendingStartOwner: UUID? {
        didSet {
            if oldValue != nil, mcpPendingStartOwner == nil {
                onStartAdmissionReleased?()
            }
        }
    }

    /// Called when startup admission is released: the head-of-line ticket resolved, the MCP start
    /// that owned the pending start gave it up, or a binding transition ended. The Claude
    /// coordinator uses it to resume provider work that waited for one of them.
    var onStartAdmissionReleased: (() -> Void)?

    /// Releases the pending-start ownership `owner` holds; ownership another start took over is
    /// left alone.
    func releaseMCPPendingStartOwnership(_ owner: UUID) {
        if mcpPendingStartOwner == owner {
            mcpPendingStartOwner = nil
        }
    }

    /// Whether the start of `owner` still holds the pending-start flag. It doesn't once it has a ticket.
    func holdsMCPPendingStart(owner: UUID) -> Bool {
        mcpFollowUpRunPending && mcpPendingStartOwner == owner
    }

    /// The chat of an Explore agent whose control ended because another window took the chat. The agent
    /// that started it can still ask for its result.
    var releasedExploreSessionID: UUID?
    var isExploreAgent: Bool {
        guard let mcpControlContext else {
            return releasedExploreSessionID != nil && releasedExploreSessionID == activeAgentSessionID
        }
        return mcpControlContext.taskLabelKind == .explore
    }

    /// Whether this session was originally created by an MCP client.
    var isMCPOriginated: Bool = false
    /// Lifetime classification for sessions created, controlled, parented, or pending activation through MCP.
    /// A nonzero activation generation remains authoritative after live control is released.
    var isMCPRelated: Bool {
        parentSessionID != nil
            || mcpControlContext != nil
            || isMCPOriginated
            || mcpControlActivationGeneration != 0
    }

    /// Persisted logical-root to worktree bindings for this Agent session.
    var worktreeBindings: [AgentSessionWorktreeBinding] = []
    /// Persisted resumable worktree-merge operations for this Agent session.
    var worktreeMergeOperations: [AgentSessionWorktreeMergeOperation] = []
    /// Permission profile for the current session. Set to `.mcpSafeDefaults`
    /// when MCP control is active, `.userConfigured` otherwise.
    var permissionProfile: AgentModeViewModel.AgentPermissionProfile = .userConfigured

    // Instruction queue for when user sends while agent is not waiting (shared across all runners)
    var pendingInstructions: [AgentQueuedInstruction] = []
    let codexSteerAckTracker = CodexSteerAckTracker()

    /// Claude-only steering queue — carries the whole message for restoration on cancel/failure
    struct ClaudeSteeringInstruction: Equatable, Identifiable {
        let id: UUID
        /// The Claude run this steering message was queued against.
        let targetRunID: UUID?
        /// The text we actually send to the provider (may include workflow wrapping, etc.)
        let providerText: String
        let message: AgentQueuedInstruction.Message
        let createdAt: Date
        /// Claude turn completions protected by this accepted steering instruction.
        var supersedingProtectedTurnIDs: Set<UUID> = []

        /// The Claude runner attempt this steering message was queued against.
        var targetRunAttemptID: UUID? {
            message.targetRunAttemptID
        }
    }

    /// The workflow a typed message was sent with, and `userWorkflowSelectionMutationGeneration` at
    /// that moment. A message that comes back restores the workflow only if the user hasn't chosen
    /// again since.
    struct SentWorkflowSelection: Equatable {
        let workflow: AgentWorkflowDefinition
        let mutationGeneration: UInt64
    }

    var pendingClaudeSteeringInstructions: [ClaudeSteeringInstruction] = []
    /// Claude turn IDs whose terminal events should be treated as superseded by accepted steering.
    var claudeSupersedingProtectedTurnIDs: Set<UUID> = []

    /// The task that drains `pendingClaudeSteeringInstructions` one steer at a time, and the attempt
    /// it sends for. The record is written and cleared as one value, so a flush that ends late can
    /// neither clear its successor's record nor keep a later attempt open.
    struct ClaudeSteeringFlush {
        let id: UUID
        let attemptID: UUID
        let task: Task<Void, Never>
    }

    var claudeSteeringFlush: ClaudeSteeringFlush?

    /// A Claude steer that left the queue and whose send hasn't returned yet.
    struct ClaudeSteerBeingSent {
        let steering: ClaudeSteeringInstruction
        /// Set right before the write, and cleared again when the send reports that it wrote
        /// nothing. While it's set, Claude Code may have the steer.
        var inputWasAttempted = false
        /// The typed messages that the end of the run already returned before this one. Nil until the
        /// end of the run has settled this steer.
        var typedMessagesReturnedFirst: [AgentQueuedInstruction.Message]?
    }

    /// The Claude steers being sent, by steer ID. The end of a run takes a steer whose write hasn't
    /// begun out of here and returns it. One whose write has begun stays until its send returns,
    /// after `claudeSteeringFlush` is cleared.
    var claudeSteersBeingSent: [UUID: ClaudeSteerBeingSent] = [:]

    /// The transcript rows of Claude steers that are queued or being sent. Text that recounts the
    /// conversation to a new process leaves them out, because each is still sent by itself or comes
    /// back unsent.
    var unsentClaudeSteerItemIDs: Set<UUID> {
        Set((claudeSteersBeingSent.values.map(\.steering) + pendingClaudeSteeringInstructions)
            .compactMap(\.message.optimisticUserItemID))
    }

    /// What `agent_run` reports about messages it sent to the current or last run that were accepted
    /// and then not delivered, or possibly not. A new run clears them, unless it continues the
    /// previous one for `agent_run`'s callers.
    private(set) var undeliveredAgentRunNotes: [String] = []

    /// Adds `note` once. Messages sent to one run can fail for different reasons, and the caller
    /// needs each of them.
    func addUndeliveredAgentRunNote(_ note: String) {
        guard !undeliveredAgentRunNotes.contains(note) else { return }
        undeliveredAgentRunNotes.append(note)
    }

    /// Error rows that say a Claude steer couldn't be sent while its attempt went on. They don't
    /// explain why a run failed, and a later run's lookup can still reach them.
    var claudeUnsentSteerErrorItemIDs: Set<UUID> = []

    /// The text of the latest error row that can explain why the run failed, from the latest turn
    /// first. Rows that only say a steer couldn't be sent are passed over.
    func latestRunFailureText() -> String? {
        AgentTranscriptIO.latestErrorText(
            from: transcript,
            latestTurnOnly: true,
            excluding: claudeUnsentSteerErrorItemIDs
        ) ?? AgentTranscriptIO.latestErrorText(
            from: transcript,
            latestTurnOnly: false,
            excluding: claudeUnsentSteerErrorItemIDs
        )
    }

    /// Whether a steer queued for `attemptID` waits to be sent, or a flush for that attempt is
    /// running. Either keeps the attempt from ending on an answer.
    func hasPendingClaudeSteering(for attemptID: UUID) -> Bool {
        claudeSteeringFlush?.attemptID == attemptID
            || pendingClaudeSteeringInstructions.contains { $0.targetRunAttemptID == attemptID }
    }

    /// ACP steering queue — carries text accepted for serialized live steering.
    struct ACPSteeringInstruction: Identifiable {
        let id: UUID
        /// The ACP process run this steering message was queued against.
        let targetRunID: UUID?
        /// The ACP runner attempt this steering message was queued against.
        let targetRunAttemptID: UUID?
        /// The steering text we actually send to the provider (may include workflow wrapping, etc.)
        let providerText: String
        /// The active ACP prompt's user text when this steering was queued. Some
        /// providers drop the cancelled prompt from provider history, so the flush
        /// re-bundles this with `providerText` after session/cancel.
        let interruptedPromptProviderText: String?
        let message: AgentQueuedInstruction.Message
        let createdAt: Date
    }

    var pendingACPSteeringInstructions: [ACPSteeringInstruction] = []
    /// Task that drains `pendingACPSteeringInstructions` one-by-one, waiting for MCP tool idle between each.
    var acpSteeringFlushTask: Task<Void, Never>?

    /// Number of upcoming turnCompleted events that should be treated as intermediate
    /// because we successfully queued a follow-up prompt during the same run.
    var pendingSupersedingTurnCompletionsUpdatedAt: Date?
    var pendingSupersedingTurnCompletions: Int = 0 {
        didSet {
            if oldValue != pendingSupersedingTurnCompletions {
                pendingSupersedingTurnCompletionsUpdatedAt = Date()
            }
        }
    }

    struct CodexPendingAuthRetryTurn {
        var text: String
        var images: [AgentImageAttachment]
        var model: String?
        var reasoningEffort: String?
        var serviceTier: String?
        var attachmentReservationID: UUID?
        var delivery: CodexDelivery?
        var expectedTurnID: String?
        let retry: CodexAgentModeCoordinator.CodexSignInRetry
    }

    enum CodexTurnKind: String {
        case user
        case compact
        case review
        case unknown
    }

    struct CodexHookGateBindingIdentity: Equatable {
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
    }

    struct CodexAuthoritativeTurnIdentity: Equatable {
        let threadID: String
        let turnID: String
        let turnKind: CodexTurnKind
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    struct CodexAnonymousTurnLiveness: Equatable {
        let threadID: String
        let turnKind: CodexTurnKind
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    enum CodexFallbackOrigin: Equatable {
        case manual
        case mcp(attemptID: UUID)

        var isMCP: Bool {
            switch self {
            case .mcp:
                true
            case .manual:
                false
            }
        }
    }

    /// FIFO turn-taking for one session's Codex sends. A granted turn ends with `finish`; a
    /// cancelled ticket never needs one, because the serving cursor skips it.
    ///
    /// A cancellation stays recorded until the cursor passes the ticket, so it holds whether the
    /// ticket's task reaches `awaitTurn` before or after the cancel. A ticket the cursor already
    /// passed was cancelled while serving and is refused rather than left waiting for a turn that
    /// will never come.
    @MainActor
    final class CodexDispatchSerialGate {
        /// What ended the run that the waiting messages were for.
        enum StopReason {
            case userStop
            case processExited
        }

        private var nextTicket: UInt64 = 0
        private var servingTicket: UInt64 = 0
        private var cancelledTickets: Set<UInt64> = []
        private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]

        private var stopHandlers: [UInt64: (StopReason) -> Void] = [:]
        /// Handlers of the sends that answer a stop themselves, until those sends have ended.
        private var claimedHandlers: [UInt64: (StopReason) -> Void] = [:]
        private var preparingTicket: UInt64?
        private var stoppedSteerReports: [UInt64: [() -> Void]] = [:]

        /// `whilePreparing` marks the send being served. A stop takes its message, but its turn still
        /// ends with `finish`, so the next send can't overlap what is left of its preparation.
        func onStop(_ ticket: UInt64, whilePreparing: Bool = false, _ handler: @escaping (StopReason) -> Void) {
            stopHandlers[ticket] = handler
            if whilePreparing {
                preparingTicket = ticket
            }
        }

        /// From here on the send answers a stop itself. Returns false if its message was already taken.
        func claimSubmission(_ ticket: UInt64) -> Bool {
            guard let handler = stopHandlers.removeValue(forKey: ticket) else { return false }
            claimedHandlers[ticket] = handler
            return true
        }

        /// Returns the ticket whose steer reports the caller makes after the stop, or nil if a send in
        /// progress makes them when it ends.
        func stopWaitingSubmissions(
            excluding startup: AgentRunStartupTicket?,
            reason: StopReason = .userStop
        ) -> UInt64? {
            // Each restored draft goes above the previous one. Claim them before waking any task.
            let head = servingTicket
            // A stop cancels the send being prepared, which then returns its message. An exit leaves it waiting.
            if reason == .processExited, preparingTicket == head, let handler = claimedHandlers.removeValue(forKey: head) {
                stopHandlers[head] = handler
            }
            for ticket in stopHandlers.keys.sorted(by: >) where ticket >= head && !cancelledTickets.contains(ticket) {
                guard startup?.followerDispatchGateTickets.contains(ticket) != true else { continue }
                stopHandlers.removeValue(forKey: ticket)?(reason)
                if ticket != preparingTicket {
                    cancel(ticket)
                }
            }
            // With no send in progress, let the caller withdraw queued drafts before adding errors.
            return servingTicket != head ? head : nil
        }

        /// Takes every message that is still on its way, because the chat is about to be dropped. A stop
        /// leaves some of them to their sends, which could only return them after the drop. The send being
        /// served still ends its own turn.
        func takeMessagesBeforeDrop() {
            let handlers = stopHandlers.merging(claimedHandlers) { handler, _ in handler }
            stopHandlers.removeAll()
            claimedHandlers.removeAll()
            for (ticket, handler) in handlers.sorted(by: { $0.key > $1.key }) {
                handler(.userStop)
                if ticket != servingTicket {
                    cancel(ticket)
                }
            }
        }

        /// An error inserted before the held send withdraws would count as its reply and keep it saved.
        func reportAfterCurrentSend(_ report: @escaping () -> Void) {
            stoppedSteerReports[servingTicket, default: []].append(report)
        }

        func reportStoppedSteers(after ticket: UInt64) {
            // Replace the oldest request first so a later error can't count as its reply.
            (stoppedSteerReports.removeValue(forKey: ticket) ?? []).reversed().forEach { $0() }
        }

        func reportAllStoppedSteers() {
            stoppedSteerReports.keys.sorted().forEach { reportStoppedSteers(after: $0) }
        }

        func issueTicket() -> UInt64 {
            defer { nextTicket &+= 1 }
            return nextTicket
        }

        /// Whether a ticket was issued and is neither finished nor cancelled, the one being served
        /// included.
        var hasOutstandingTicket: Bool {
            servingTicket < nextTicket
        }

        func awaitTurn(_ ticket: UInt64) async -> Bool {
            if ticket < servingTicket || cancelledTickets.contains(ticket) {
                return false
            }
            if ticket == servingTicket {
                return true
            }
            return await withCheckedContinuation { continuation in
                waiters[ticket] = continuation
            }
        }

        func finish(_ ticket: UInt64) {
            reportStoppedSteers(after: ticket)
            claimedHandlers.removeValue(forKey: ticket)
            cancel(ticket)
        }

        func cancel(_ ticket: UInt64) {
            guard ticket >= servingTicket else { return }
            cancelledTickets.insert(ticket)
            waiters.removeValue(forKey: ticket)?.resume(returning: false)
            if ticket == servingTicket {
                advanceServingTicket()
            }
        }

        #if DEBUG
            func test_hasWaiter(for ticket: UInt64) -> Bool {
                waiters[ticket] != nil
            }

            var test_cancellationMarkerCount: Int {
                cancelledTickets.count
            }
        #endif

        private func advanceServingTicket() {
            // Once passed, a ticket is refused by the `ticket < servingTicket` check, so its marker
            // is no longer needed.
            cancelledTickets.remove(servingTicket)
            servingTicket &+= 1
            while cancelledTickets.remove(servingTicket) != nil {
                servingTicket &+= 1
            }
            waiters.removeValue(forKey: servingTicket)?.resume(returning: true)
        }
    }

    enum CodexFallbackReason: Equatable {
        case activeWithoutAuthoritativeIdentity
        case staleAuthoritativeIdentity
        case nonSteerableTurn(kind: CodexTurnKind)
        case noActiveTurn(failure: CodexAppServerClient.RequestFailure)
        case expectedTurnMismatch(
            expectedTurnID: String,
            actualTurnID: String?,
            failure: CodexAppServerClient.RequestFailure
        )
        case activeTurnNotSteerable(
            turnKind: String?,
            failure: CodexAppServerClient.RequestFailure
        )
    }

    /// Copies of a submission share the controller's evidence even if the runner returns cancellation.
    @MainActor
    final class CodexDelivery: Equatable {
        nonisolated let queueID = UUID()
        nonisolated static func == (lhs: CodexDelivery, rhs: CodexDelivery) -> Bool {
            lhs.queueID == rhs.queueID
        }

        /// A `returned` message is back with its sender, so its send must not write it any more.
        enum State { case unsent, uncertain, accepted, queued, returned }
        var state = State.unsent
        var chat: AgentModeViewModel.PersistentBindingTransitionToken
        private weak var viewModel: AgentModeViewModel?

        init(_ session: AgentTabSession, viewModel: AgentModeViewModel?) {
            chat = session.persistentBindingTransitionToken()
            self.viewModel = viewModel
        }

        func matches(_ session: AgentTabSession) -> Bool {
            viewModel?.sessions[chat.tabID] === session && ObjectIdentifier(session) == chat.sessionIdentity
                && session.persistentSessionBindingIdentity == chat.binding
                && session.bindingTransitionGeneration == chat.transitionGeneration
                && !session.bindingTransitionInProgress && session.canBeSaved
        }
    }

    struct CodexFallbackSubmissionContext: Equatable {
        let delivery: CodexDelivery
        var queueID: UUID {
            delivery.queueID
        }

        var providerText: String
        let images: [AgentImageAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let draftText: String
        let optimisticUserItemID: UUID?
        let origin: CodexFallbackOrigin
        let dispatchTicket: UInt64?
    }

    struct CodexFallbackBlockingTurn: Equatable {
        let threadID: String
        let turnID: String
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    /// A matching start event consumes the receipt without changing the destination of a waiting send.
    var codexDispatchTargetTurnID: String? {
        codexPendingSteerLifecycleReconciliation?.acceptedDispatchTurnID ?? codexAuthoritativeActiveTurn?.turnID
    }

    func matchesCodexDispatchTarget(generation: UUID, threadID: String?, turnID: String?) -> Bool {
        codexControllerGeneration == generation
            && codexConversationID == threadID
            && (turnID == nil || codexDispatchTargetTurnID == turnID)
    }

    struct CodexPendingSteerLifecycleReconciliation: Equatable {
        let priorIdentity: CodexAuthoritativeTurnIdentity
        let acceptedDispatchTurnID: String
    }

    enum CodexFallbackQueueState: Equatable {
        case queued
        case eligibleForSuccessor(completedTurnID: String)
        case dispatching
        case awaitingLifecycleStart
        case lifecycleStarted
    }

    struct CodexFallbackQueueEntry: Equatable, Identifiable {
        let delivery: CodexDelivery
        var id: UUID {
            delivery.queueID
        }

        let providerText: String
        let images: [AgentImageAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let model: String?
        let reasoningEffort: String?
        let serviceTier: String?
        let attachmentReservationID: UUID?
        let optimisticUserItemID: UUID?
        let draftText: String
        let origin: CodexFallbackOrigin
        let fallbackReason: CodexFallbackReason
        let originThreadID: String
        let originControllerInstanceID: ObjectIdentifier
        let originControllerGeneration: UUID
        let originRunID: UUID
        let originRunAttemptID: UUID
        var blockingTurn: CodexFallbackBlockingTurn?
        var state: CodexFallbackQueueState
    }

    /// The `/compact` this session accepted last: pending until `beginCodexCompaction` attaches the
    /// attempt it runs under.
    private struct CodexCompaction {
        let id: UUID
        /// The `agent_run` start that sent the command, if one did.
        let owner: UUID?
        let binding: AgentPersistentSessionBindingIdentity?
        var ownership: AgentRunOwnership?
    }

    private var codexCompaction: CodexCompaction?

    /// Whether a `/compact` owns this session.
    var isCodexCompactionInFlight: Bool {
        codexCompactionInFlight != nil
    }

    /// The `/compact` that owns this session, from its acceptance until its run attempt ends. Its
    /// `attemptID` is nil while the command waits.
    ///
    /// A running compaction reads the attempt and not the tracked turn kinds, because a replaced
    /// controller clears those while the attempt stays active. A pending one compares the binding,
    /// because another chat can be put on this session object while the command waits, and that chat
    /// has no compaction of its own. The provider is read too, because a chat that isn't loaded yet
    /// hasn't locked it.
    var codexCompactionInFlight: (id: UUID, owner: UUID?, attemptID: UUID?)? {
        guard selectedAgent == .codexExec, let codexCompaction else { return nil }
        let ownsSession = if let ownership = codexCompaction.ownership {
            ownership == activeRunOwnership
        } else {
            codexCompaction.binding == persistentSessionBindingIdentity
        }
        guard ownsSession else { return nil }
        return (codexCompaction.id, codexCompaction.owner, codexCompaction.ownership?.attemptID)
    }

    func acceptCodexCompaction() -> UUID {
        let id = UUID()
        codexCompaction = CodexCompaction(id: id, owner: mcpPendingStartOwner, binding: persistentSessionBindingIdentity)
        return id
    }

    /// Whether the accepted `/compact` with this ID still waits. One that was withdrawn doesn't.
    private func isCodexCompactionWaiting(_ id: UUID) -> Bool {
        guard let codexCompaction else { return false }
        return codexCompaction.id == id && codexCompaction.ownership == nil
    }

    /// Whether the `/compact` with this ID was withdrawn, asked before it begins. It then sends nothing
    /// and reports nothing, also when Codex fails to start. Without an ID, nothing was withdrawn.
    func wasCodexCompactionWithdrawn(_ id: UUID?) -> Bool {
        id.map { !isCodexCompactionWaiting($0) } ?? false
    }

    /// Withdraws the `/compact` with this ID before it begins. Returns whether it did.
    func withdrawWaitingCodexCompaction(_ id: UUID) -> Bool {
        guard isCodexCompactionWaiting(id), codexCompactionInFlight?.id == id else { return false }
        codexCompaction = nil
        return true
    }

    /// Whether the accepted `/compact` with this ID may begin its compaction: its record is still
    /// pending, and the chat that accepted it is still on this session with no rebind under way.
    func canBeginCodexCompaction(_ id: UUID) -> Bool {
        isCodexCompactionWaiting(id) && codexCompaction?.binding == persistentSessionBindingIdentity
            && !bindingTransitionInProgress
    }

    func attachCodexCompaction(to ownership: AgentRunOwnership) {
        codexCompaction?.ownership = ownership
    }

    /// Whether a message is on its way to Codex: a start that isn't dispatched yet, or a message
    /// waiting for its dispatch turn, queued behind a turn, or being sent from that queue. The last
    /// one counts until its request returns, because a failed request ends the run that is current
    /// then. After that only the run counts.
    var hasCodexSendInFlight: Bool {
        if hasPendingStartup || codexDispatchSerialGate.hasOutstandingTicket || !codexFallbackQueue.isEmpty {
            return true
        }
        return switch codexFallbackDispatchInFlight?.state {
        case .dispatching, .lifecycleStarted: true
        case nil, .awaitingLifecycleStart, .queued, .eligibleForSuccessor: false
        }
    }

    /// Drops the record of a `/compact` that ended before it began, also when the chat has another
    /// binding by now.
    func releaseUnstartedCodexCompaction(_ id: UUID) {
        if isCodexCompactionWaiting(id) {
            codexCompaction = nil
        }
    }

    /// The follow-ups queued behind a finished Codex turn, while that turn's result is published. No
    /// message can join them before the first one's run begins, so a batch that differs holds other
    /// work.
    struct CodexFollowUpBatch: Equatable {
        let queueIDs: [UUID]
        let headState: CodexFallbackQueueState
    }

    /// The batch that waits now, or nil if the first follow-up can't begin its run or has begun it.
    var codexFollowUpsAwaitingPublication: CodexFollowUpBatch? {
        guard selectedAgent == .codexExec, !runState.isActive, activeRunOwnership == nil,
              codexFallbackDispatchInFlight == nil,
              let head = codexFallbackQueue.first,
              case let .eligibleForSuccessor(completedTurnID) = head.state,
              head.blockingTurn?.turnID == completedTurnID,
              codexFallbackQueue.allSatisfy({ $0.delivery.state == .queued && $0.delivery.matches(self) }),
              codexController.map(ObjectIdentifier.init) == head.originControllerInstanceID,
              codexControllerGeneration == head.originControllerGeneration,
              codexConversationID == head.originThreadID,
              runID == head.originRunID
        else { return nil }
        return CodexFollowUpBatch(queueIDs: codexFallbackQueue.map(\.id), headState: head.state)
    }

    var codexPendingTurnKind: CodexTurnKind?
    var codexPendingAuthRetryTurn: CodexPendingAuthRetryTurn?
    var codexAuthoritativeActiveTurn: CodexAuthoritativeTurnIdentity?
    var codexAnonymousActiveTurn: CodexAnonymousTurnLiveness?
    var codexRoutingObservedTurnID: String?
    var codexPendingSteerLifecycleReconciliation: CodexPendingSteerLifecycleReconciliation?
    var codexFallbackQueue: [CodexFallbackQueueEntry] = []
    var codexFallbackDispatchInFlight: CodexFallbackQueueEntry?
    /// The last queued message that began a run of its own after a turn, and that run's attempt.
    var codexFallbackSuccessor: (queueID: UUID, attemptID: UUID)?
    /// Bridges follow-ups that were queued before their turn had an identity to that turn. For a
    /// hook-gate owner's turn, whichever of the accepted `turn/start` receipt or the lifecycle
    /// start arrives first supplies the value, because the two race. For any other turn, the
    /// lifecycle start does. It is transient by design: the turn's terminal event either
    /// upgrades it to the identity-derived blocker or resolves the queue outright.
    var codexFallbackHookGateOwnerBlocker: CodexFallbackBlockingTurn?
    var codexFallbackPumpTask: Task<Void, Never>?
    var codexFallbackSuccessorRetryTask: Task<Void, Never>?
    let codexDispatchSerialGate = CodexDispatchSerialGate()

    // Instruction steering coordination state
    var instructionContinuation: CheckedContinuation<UserInstructionResponse, Error>?
    var instructionTimeoutTask: Task<Void, Never>?
    var instructionWaitID: UUID?

    /// Agent run — transient run-attempt lifecycle/settlement state is owned by
    /// the extracted `AgentRunAttemptLifecycle` facade. Run identity is
    /// read-only here; mutation happens only through the named operations
    /// below (`installRunID`, `clearRunID(ifCurrent:)`) or the
    /// host-authoritative `AgentModeProcessRunIdentity.clearProcessRunID(for:)`.
    let runLifecycle = AgentRunAttemptLifecycle()

    var runID: UUID? {
        runLifecycle.currentRunID
    }

    /// Installs the provider process run identity for a starting or resumed
    /// run. The installing path owns the identity until it is cleared.
    func installRunID(_ runID: UUID) {
        runLifecycle.installRunID(runID)
    }

    /// Clears the run ID only when it still matches the caller's run, so a
    /// stale cleanup cannot clear a successor run's identity.
    @discardableResult
    func clearRunID(ifCurrent runID: UUID) -> Bool {
        runLifecycle.clearRunID(ifCurrent: runID)
    }

    var activeRunOwnership: AgentRunOwnership? {
        runLifecycle.activeOwnership
    }

    var activeRunAttemptID: UUID? {
        activeRunOwnership?.attemptID
    }

    var activeRunLiveness: AgentRunLivenessSnapshot? {
        runLifecycle.liveness
    }

    var provider: HeadlessAgentProvider?
    var agentTask: Task<Void, Never>? {
        didSet { agentTaskOwnerToken = nil }
    }

    /// Identifies the runner that installed `agentTask` through `installAgentTask`, so that
    /// runner's cleanup cannot clear a task a successor installed after it.
    private(set) var agentTaskOwnerToken: UUID?

    func installAgentTask(_ task: Task<Void, Never>, ownerToken: UUID) {
        agentTask = task
        agentTaskOwnerToken = ownerToken
    }

    func clearAgentTask(ownedBy ownerToken: UUID) {
        guard agentTaskOwnerToken == ownerToken else { return }
        agentTask = nil
    }

    /// The latest head-of-line startup ticket. It is kept after resolution so work bound to it
    /// can still recognize that it was cancelled or superseded; only an unresolved ticket counts
    /// as pending startup.
    private(set) var startupTicket: AgentRunStartupTicket?

    var unresolvedStartupTicket: AgentRunStartupTicket? {
        guard let startupTicket, startupTicket.isUnresolved else { return nil }
        return startupTicket
    }

    var hasPendingStartup: Bool {
        unresolvedStartupTicket != nil
    }

    // Settings (per-tab)

    var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue else { return }
            // Pending Claude occupancy belongs to the old provider, not the shared usage object.
            // Window and counts stay; only the pending marker is cleared.
            if codexContextUsage?.awaitingPostCompactionUsage != nil {
                codexContextUsage?.awaitingPostCompactionUsage = nil
            }
            // The cap came from the previous provider's process; the next process reports its own.
            claudeAutoCompactWindowTokens = nil
            reconcileContextWindowAfterIdentityChange()
        }
    }

    var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            // A different model can have a different window. The cap stays: a model switch can
            // happen inside the same process.
            guard selectedModelRaw != oldValue else { return }
            reconcileContextWindowAfterIdentityChange()
        }
    }

    /// The effective window belongs to a provider and model, so a switch recomputes it at once
    /// rather than leaving the previous identity's window in place until the next usage event.
    private func reconcileContextWindowAfterIdentityChange() {
        guard ClaudeContextUsageEstimator.estimatesUsage(for: selectedAgent) else { return }
        ClaudeContextUsageEstimator.reconcileContextWindow(session: self, createsUsage: false)
    }

    var selectedReasoningEffortRaw: String?
    private var acpModelParameterSelectionRevisionByIdentity: [ACPModelParameterIdentity: UInt64] = [:]
    private var nextACPModelParameterSelectionRevision: UInt64 = 0
    var acpModelParameterSelections: [ACPModelParameterSelection] = [] {
        didSet {
            let oldByIdentity = Self.acpModelParameterSelectionsByIdentity(oldValue)
            let newByIdentity = Self.acpModelParameterSelectionsByIdentity(acpModelParameterSelections)
            for identity in Set(oldByIdentity.keys).union(newByIdentity.keys)
                where oldByIdentity[identity] != newByIdentity[identity]
            {
                advanceACPModelParameterSelectionRevision(for: identity)
            }
        }
    }

    var autoEditEnabled: Bool = true

    /// The user's own Auto Edit setting. While MCP control forces Auto Edit on, `autoEditEnabled`
    /// holds control's value and this holds the value control restores when it ends.
    var userAutoEditEnabled: Bool {
        get {
            guard let context = mcpControlContext, context.forceAutoEditEnabled else { return autoEditEnabled }
            return context.autoEditEnabledBeforeOverride
        }
        set {
            guard var context = mcpControlContext, context.forceAutoEditEnabled else {
                autoEditEnabled = newValue
                return
            }
            context.autoEditEnabledBeforeOverride = newValue
            mcpControlContext = context
        }
    }

    /// Volatile ownership for an accepted explicit write. This is intentionally
    /// separate from durable selections so stale asynchronous rollbacks cannot
    /// overwrite a newer selection, including a normalized no-op write.
    func recordAcceptedACPModelParameterWrite(_ selections: [ACPModelParameterSelection]) {
        for selection in ACPModelParameterSelection.normalized(selections) {
            advanceACPModelParameterSelectionRevision(for: selection.identity)
        }
    }

    func acpModelParameterSelectionRevision(for identity: ACPModelParameterIdentity) -> UInt64 {
        acpModelParameterSelectionRevisionByIdentity[identity] ?? 0
    }

    private func advanceACPModelParameterSelectionRevision(for identity: ACPModelParameterIdentity) {
        nextACPModelParameterSelectionRevision &+= 1
        acpModelParameterSelectionRevisionByIdentity[identity] = nextACPModelParameterSelectionRevision
    }

    private static func acpModelParameterSelectionsByIdentity(
        _ selections: [ACPModelParameterSelection]
    ) -> [ACPModelParameterIdentity: ACPModelParameterSelection] {
        selections.reduce(into: [ACPModelParameterIdentity: ACPModelParameterSelection]()) { result, selection in
            result[selection.identity] = selection
        }
    }

    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    /// Draft text for input field
    var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            draftMutationGeneration &+= 1
        }
    }

    private(set) var draftMutationGeneration: UInt64 = 0

    /// Returned text in `draftText` that the tab's editor hasn't shown yet. The editor can receive
    /// one restoration event for several returns, and it can leave the tab before one arrives. Until
    /// it shows this text, what it stores goes below it, so the older draft it holds can't overwrite
    /// what came back.
    var returnedDraftTextNotShown = ""

    /// A link opened this chat in the tab, whose editor still holds the text of the chat before it.
    /// Until the editor shows this chat's draft, what it stores doesn't belong here.
    var editorShowsReplacedChat = false

    /// What the tab's editor stored last, and what it had stored when the tab's previous session was
    /// dropped with all of it in the chat's file. The editor can store the latter again until it shows
    /// this session's draft.
    var editorText: String?
    var editorTextInFile: String?

    /// Selected workflow template for next message
    var selectedWorkflow: AgentWorkflowDefinition?
    var userWorkflowSelectionMutationGeneration: UInt64 = 0

    // Pending image attachments for the next user turn
    @Published var pendingImageAttachments: [AgentImageAttachment] = []
    @Published var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    /// What the composer holds, in the form the chat's file keeps, or nil when there is nothing to keep.
    var unsentMessage: AgentUnsentMessage? {
        let message = AgentUnsentMessage(
            text: draftText,
            images: pendingImageAttachments,
            taggedFiles: pendingTaggedFileAttachments,
            workflowID: selectedWorkflow?.id
        )
        return message.isEmpty ? nil : message
    }

    /// The unsent message the chat's file holds.
    var savedUnsentMessage: AgentUnsentMessage?
    /// The model in the chat's file, if there is a file and it names one.
    var savedModelRaw: String?
    var attachmentsPendingProviderConsumptionCleanup: [AgentImageAttachment] = []
    var attachmentTurnState: AgentModeViewModel.AttachmentTurnState = .idle

    // Provider session ID for resumption (e.g., Claude CLI session_id)
    var providerSessionID: String?
    var providerCleanupHandle: ProviderConversationCleanupHandle?
    var providerTokenUsageByTurn: [AgentTokenUsagePersist] = []
    /// One queued user turn's input-token estimate, owned by the submission (its optimistic user
    /// item) it was queued for. Every turn and steering delivery takes only the estimates of the
    /// submissions it delivers, so withdrawn or still-waiting work never lends its estimate to
    /// another turn.
    struct PendingUserInputTokenEstimate: Equatable {
        let submissionID: UUID
        var tokens: Int
    }

    var pendingNonCodexUserInputTokenQueue: [PendingUserInputTokenEstimate] = []

    func removeQueuedUserInputTokenEstimates(forSubmissions submissionIDs: [UUID]) {
        guard !submissionIDs.isEmpty else { return }
        let withdrawn = Set(submissionIDs)
        pendingNonCodexUserInputTokenQueue.removeAll { withdrawn.contains($0.submissionID) }
    }

    func takeQueuedUserInputTokenEstimate(forSubmission submissionID: UUID) -> PendingUserInputTokenEstimate? {
        guard let index = pendingNonCodexUserInputTokenQueue.firstIndex(where: { $0.submissionID == submissionID })
        else { return nil }
        return pendingNonCodexUserInputTokenQueue.remove(at: index)
    }

    func replaceQueuedUserInputTokenEstimate(forSubmission submissionID: UUID, tokens: Int) {
        guard let index = pendingNonCodexUserInputTokenQueue.firstIndex(where: { $0.submissionID == submissionID })
        else { return }
        pendingNonCodexUserInputTokenQueue[index].tokens = tokens
    }

    /// Folds the estimates of submissions delivered together as one instruction into the entry of
    /// `target`, so the single turn that delivers them consumes all of them.
    func mergeQueuedUserInputTokenEstimates(of submissionIDs: [UUID], into target: UUID) {
        let merged = Set(submissionIDs).union([target])
        let entries = pendingNonCodexUserInputTokenQueue.filter { merged.contains($0.submissionID) }
        guard !entries.isEmpty else { return }
        pendingNonCodexUserInputTokenQueue.removeAll { merged.contains($0.submissionID) }
        pendingNonCodexUserInputTokenQueue.append(.init(submissionID: target, tokens: entries.map(\.tokens).reduce(0, +)))
    }

    var activeNonCodexTurnTokenAccumulator: AgentModeViewModel.NonCodexTurnTokenAccumulator?

    /// Starts usage accounting for a turn Claude Code started by itself. No user input belongs to
    /// it, and queued submissions keep their estimates for the turns that send them.
    func beginProviderInitiatedTurnAccounting() {
        activeNonCodexTurnTokenAccumulator = .init()
    }

    // Codex native session identifiers and metadata
    var codexConversationID: String?
    var codexRolloutPath: String?
    var codexModel: String?
    var codexReasoningEffort: String?
    @Published var codexContextUsage: AgentContextUsage? = nil
    @Published var contextUsageSnapshot: ContextUsageSnapshot? = nil
    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` from the running Claude-native process's launch
    /// environment, as reported by its runtime init. Not persisted: each launch reports it again.
    /// Cleared when the provider changes, the conversation resets or a conversation is hydrated,
    /// because it describes one process. A model switch keeps it.
    var claudeAutoCompactWindowTokens: Int?

    /// The model's own context capacity as the provider last reported it, before any auto-compact
    /// cap. Persisted with the provider and model it describes.
    var contextWindowCapacity: AgentContextWindowCapacity?

    /// The stored capacity, only while the provider and base model it was reported for stay selected.
    var identityValidContextWindowCapacity: Int? {
        guard let contextWindowCapacity,
              contextWindowCapacity.tokens > 0,
              contextWindowCapacity.agentRaw == selectedAgent.rawValue,
              contextWindowCapacity.modelRaw == AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        else { return nil }
        return contextWindowCapacity.tokens
    }

    func recordContextWindowCapacity(_ tokens: Int) {
        guard tokens > 0 else { return }
        let next = AgentContextWindowCapacity(
            tokens: tokens,
            agentRaw: selectedAgent.rawValue,
            modelRaw: AgentContextWindowCapacity.modelKey(forRaw: selectedModelRaw)
        )
        guard contextWindowCapacity != next else { return }
        contextWindowCapacity = next
        isDirty = true
    }

    /// The auto-compact window, only while a Claude-native provider is selected.
    var activeClaudeAutoCompactWindowTokens: Int? {
        selectedAgent.usesClaudeNativeRuntime ? claudeAutoCompactWindowTokens : nil
    }

    var contextCompactedAt: Date?
    var codexNeedsReconnect: Bool = false
    var codexNativeStartupDisposition: AgentModeViewModel.CodexNativeStartupDisposition?
    var codexResumeTimeoutState: AgentModeViewModel.CodexResumeTimeoutState = .init()
    var codexToolPreferencesGeneration: Int = 0
    var codexController: (any CodexSessionControlling)? {
        didSet {
            let oldIdentity = oldValue.map { ObjectIdentifier($0) }
            let newIdentity = codexController.map { ObjectIdentifier($0) }
            guard oldIdentity != newIdentity else { return }
            resetCodexHookGateBinding()
            codexControllerGeneration = UUID()
            codexAuthoritativeActiveTurn = nil
            codexAnonymousActiveTurn = nil
            codexRoutingObservedTurnID = nil
            // A replaced controller can never deliver the lifecycle of a turn the previous
            // one accepted, so a surviving blocker would gate the fallback pump on an event
            // that is never coming. Disposition of the entries themselves belongs to the
            // coordinator, which retires the queue with the controller.
            codexFallbackHookGateOwnerBlocker = nil
        }
    }

    private(set) var codexControllerGeneration = UUID()
    /// The permission profile the current Codex controller was created with.
    /// Used to detect when MCP control changes require controller recycling.
    var codexControllerPermissionProfile: AgentModeViewModel.AgentPermissionProfile?
    /// The task label kind the current Codex controller was created with.
    /// Used to detect when role-specific native tool overrides require controller recycling.
    var codexControllerTaskLabelKind: AgentModelCatalog.TaskLabelKind?
    /// The launch/execution directory pair the current Codex controller was created with.
    /// Controller replacement key: the provider is recycled when either directory changes,
    /// e.g. when a session worktree binding moves the execution cwd.
    var codexControllerWorkspacePaths: CodexRuntimeWorkspacePaths?
    struct CodexControllerFeatureState: Equatable {
        var computerUseEnabled: Bool
        var goalSupportEnabled: Bool
        var reasoningSummariesEnabled: Bool
        var memoriesEnabled: Bool
        var capabilities: CodexCapabilitySettings = .disabled
    }

    var pendingCodexComputerUseActivation: AgentModeViewModel.CodexComputerUseActivation?
    var codexControllerFeatureState: CodexControllerFeatureState?
    var wantsCodexComputerUseForNextTurn: Bool {
        pendingCodexComputerUseActivation != nil
    }

    var claudeController: (any NativeAgentRuntimeControlling)?
    var acpController: ACPAgentSessionController?

    /// Whether RepoPrompt holds a Claude, Codex or ACP native runtime for this session. It turns
    /// false as soon as a runtime is detached, while its process may still be exiting, and it stays
    /// true for a runtime whose process crashed until the next run detaches it. A headless CLI
    /// provider is attached only during a run, so it isn't counted.
    var hasAttachedProviderRuntime: Bool {
        claudeController != nil || codexController != nil || acpController != nil
    }

    var codexEventTask: Task<Void, Never>?
    var codexEventTaskRunID: UUID?
    var codexLastEventAt: Date?
    var codexWatchdogState: AgentModeViewModel.CodexWatchdogState = .init()
    var codexNativeToolLiveness: AgentModeViewModel.CodexNativeToolLivenessState = .init()
    /// Turn IDs started during the current run attempt, used to filter stale turnCompleted events.
    var claudeExpectedTurnIDs: Set<UUID> = []
    /// Host inputs Claude accepted during the current attempt that supersede the work read before
    /// them, whatever steering protected later. A steer delivered during a reply joins that reply
    /// instead, so it isn't one.
    var claudeSupersedingHostTurnIDs: Set<UUID> = []
    /// Turns Claude Code started by itself that the current attempt read after its own work began.
    /// Each still needs an owner, so a host answer can't end the attempt while one is open.
    var claudeLiveSuccessorTurnIDs: Set<UUID> = []
    /// The lowest sequence index whose assistant row a Claude attempt's final reply may replace.
    /// It moves forward when a turn Claude Code started by itself begins its own output.
    var claudeProviderOutputBoundary: (attemptID: UUID, startSequenceIndex: Int)?
    /// The transcript row a Claude attempt's terminal belongs to, when it isn't the latest user row.
    var claudeTerminalAnchor: (ownership: AgentRunOwnership, anchor: AgentRunTerminalCommitBarrier.TerminalAnchor)?
    /// The current Claude attempt has a turn Claude Code registered: its first host input, or the
    /// turn it adopted. A steer waits for it, because an interrupt sent before Claude Code checks
    /// the first message's prompt fails that message. The expected and accepted sets don't show it,
    /// because both are empty again once an adopted turn has been answered.
    var claudeAttemptHasRegisteredTurn = false
    #if DEBUG
        var test_beforeClaudeInitialSendOutcome: (@MainActor () async -> Void)?
    #endif
    /// The lease of the chat's last Claude run start. Replacement processes and turns Claude Code starts itself use it.
    var claudeBootstrapLease: MCPBootstrapLease?
    /// The connection policy that `attemptID`'s latest replacement process got.
    var claudeReplacementPolicy: (attemptID: UUID, policyID: UUID)?

    /// Records a host input Claude accepted. A host input that `supersedes` replaces the provider
    /// turns the attempt read before it, so those stop holding the attempt open. A steer delivered
    /// during a reply doesn't: it joins the running work, whose outcome still counts.
    func acceptClaudeHostTurn(_ turnID: UUID, supersedes: Bool = true) {
        claudeExpectedTurnIDs.insert(turnID)
        claudeAttemptHasRegisteredTurn = true
        guard supersedes else { return }
        claudeSupersedingHostTurnIDs.insert(turnID)
        claudeLiveSuccessorTurnIDs.removeAll()
    }

    /// Clears the Claude turn bookkeeping a settled or cancelled attempt leaves behind.
    func clearClaudeTurnBookkeeping() {
        pendingSupersedingTurnCompletions = 0
        claudeSupersedingProtectedTurnIDs.removeAll()
        claudeExpectedTurnIDs.removeAll()
        claudeSupersedingHostTurnIDs.removeAll()
        claudeLiveSuccessorTurnIDs.removeAll()
        claudeAttemptHasRegisteredTurn = false
    }

    func terminalAnchor(for ownership: AgentRunOwnership) -> AgentRunTerminalCommitBarrier.TerminalAnchor {
        guard let claudeTerminalAnchor, claudeTerminalAnchor.ownership == ownership else { return .automatic }
        return claudeTerminalAnchor.anchor
    }

    var hasReconciledPersistedCodexCommandStatus: Bool = false
    var activeReasoningItemID: UUID?
    var reasoningItemIDsByGroupID: [String: UUID] = [:]
    var pendingAssistantDelta: String = ""
    var pendingCodexAssistantScope: CodexNativeSessionController.ItemScope?
    var codexAssistantRowIDByScope: [CodexNativeSessionController.ItemScope: UUID] = [:]
    var assistantDeltaFlushTask: Task<Void, Never>?
    var assistantDeltaTaskGeneration: UInt64 = 0
    var assistantDeltaFlushGeneration: UInt64 = 0
    var providerTerminalDrainGeneration: UInt64 {
        runLifecycle.providerTerminalDrainGeneration
    }

    func bumpProviderTerminalDrainGeneration() {
        runLifecycle.bumpProviderTerminalDrainGeneration()
    }

    var terminalCommitInProgress: Bool {
        runLifecycle.terminalCommitInProgress
    }

    var lastTerminalCommitRevision: AgentRunTerminalCommitRevision? {
        runLifecycle.lastTerminalCommitRevision
    }

    var lastTerminalPublicationResult: AgentRunTerminalPublicationResult? {
        runLifecycle.lastTerminalPublicationResult
    }

    var runAttemptTerminalResources: AgentRunAttemptTerminalResources? {
        runLifecycle.terminalResources
    }

    /// Handoff payload (injected into provider-facing text on first user send).
    /// Cleared only after the provider accepts the turn.
    var pendingHandoff: AgentModeViewModel.PendingHandoffState = .init()

    var isProviderSelectionLocked: Bool {
        hasSentFirstMessage && !pendingHandoff.defersProviderLockUntilSend
    }

    /// Whether the chat is new and nothing was typed, attached, or saved in it. Only then may the
    /// app move it to a connected provider by itself.
    var isUntouchedNewChat: Bool {
        isSavedChatLoaded && persistedSourceFileURL == nil && !needsSave && !runState.isActive && !hasPendingStartup
    }

    // Persistence
    /// The workspace that the tab's chat is read from and saved to, whichever workspace is active.
    var workspaceID: UUID?
    var persistedSourceFileURL: URL?
    private(set) var persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    /// The window that shows this session, until it drops it.
    weak var window: AgentModeViewModel? {
        didSet {
            if window == nil {
                AgentSavedChats.shared.release(activeAgentSessionID, by: self)
            }
        }
    }

    /// Runs while another window takes the chat. This session still saves the chat, but starts nothing.
    var lettingGo: Task<AgentChatInOtherWindow?, Never>?
    /// Why this session couldn't load its chat, when another window has it.
    var chatInOtherWindow: AgentChatInOtherWindow?
    var activeAgentSessionID: UUID? {
        persistentSessionBindingIdentity?.sessionID
    }

    private(set) var bindingTransitionGeneration: UInt64 = 0
    private(set) var bindingTransitionInProgress: Bool = false
    private(set) var persistenceMutationGeneration: UInt64 = 0
    var saveRequestGeneration: UInt64 = 0
    var parentSessionID: UUID?
    /// Whether the session holds its saved chat, or has none to hold: no link, a new chat, or a
    /// link whose file doesn't exist. Installing a link resets it, and for a link to a saved chat
    /// only a load sets it. Saves, turns, worktree routing, and the sidebar rely on it.
    var hasLoadedPersistedState: Bool = false {
        didSet {
            if hasLoadedPersistedState {
                AgentSavedChats.shared.setHolder(self)
            }
        }
    }

    private(set) var authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity?
    private(set) var authoritativeHydratedBindingTransitionGeneration: UInt64?
    var persistedLoadTask: Task<Void, Never>?
    /// The link whose saved chat failed to load. Runtime-only, never saved or published.
    private var restorationFailureBinding: AgentPersistentSessionBindingIdentity?
    /// An Auto Edit switch the user made while the saved chat wasn't loaded. The load applies it
    /// instead of the saved value, so it doesn't undo the switch. Runtime-only.
    var autoEditChoiceWhileUnloaded: Bool?
    var lastActivityAt: Date = .init()
    var lastUserMessageAt: Date?
    var lastCommandOutputSaveAt: Date?
    var saveDebounceTask: Task<Void, Never>?
    var isDirty: Bool = false {
        didSet {
            if isDirty {
                persistenceMutationGeneration &+= 1
            }
        }
    }

    /// Whether the chat's file is out of date. Typing doesn't set `isDirty`, because that would
    /// write the whole chat at every pause. The next save takes the text, or the step that drops the
    /// session.
    var needsSave: Bool {
        isDirty || unsentMessage != savedUnsentMessage
    }

    var sourceItemsRevision: Int = 0
    var pendingSourceItemsMutationSummary: AgentModeViewModel.PendingSourceItemsMutationSummary?
    var pendingDerivedTranscriptRefreshReason: AgentModeViewModel.DerivedTranscriptRefreshReason?
    var derivedTranscriptRefreshTask: Task<Void, Never>?
    var derivedTranscriptRefreshGeneration: UInt64 = 0
    var derivedTranscriptSyncState: AgentModeViewModel.DerivedTranscriptSyncState?
    var pendingCommandRunningByKey: [String: CodexNativeSessionController.CommandExecutionRunningUpdate] = [:]
    var pendingCommandRunningFlushTask: Task<Void, Never>?
    var pendingCommandRunningFlushUsesLiveOutputDelay: Bool = false
    var bashLiveExecutionByKey: [String: AgentModeViewModel.BashLiveExecutionState] = [:]
    var bashLiveExecutionKeyByTranscriptItemID: [UUID: String] = [:]

    /// Sequence tracking
    var nextSequenceIndex: Int = 0

    var bashLiveExecutionByTranscriptItemID: [UUID: AgentModeViewModel.BashLiveExecutionState] {
        var result: [UUID: AgentModeViewModel.BashLiveExecutionState] = [:]
        for (itemID, key) in bashLiveExecutionKeyByTranscriptItemID {
            guard let state = bashLiveExecutionByKey[key] else { continue }
            result[itemID] = state
        }
        return result
    }

    init(tabID: UUID) {
        self.tabID = tabID
    }

    deinit {
        applyEditsApprovalSubscriptionTask?.cancel()
    }

    /// Cancels all ephemeral runtime tasks and clears transient state on this
    /// session. Called by both `prepareSessionForWindowClose` and
    /// `prepareWorkspaceSwitchSessionDiscard` before the VM performs
    /// async teardown (provider dispose, coordinator shutdown, MCP cleanup).
    ///
    /// This method is purely synchronous and touches only AgentTabSession-owned
    /// state. VM-owned interactions (cancelPendingQuestion, approval,
    /// instruction, applyEditsReview, MCP control, run cancellation) remain
    /// on the VM and are called separately by each teardown path.
    func cancelEphemeralRuntimeState() {
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
        pendingDerivedTranscriptRefreshReason = nil
        pendingCommandRunningFlushTask?.cancel()
        pendingCommandRunningFlushTask = nil
        pendingCommandRunningByKey.removeAll()
        claudeSteeringFlush?.task.cancel()
        claudeSteeringFlush = nil
        acpSteeringFlushTask?.cancel()
        acpSteeringFlushTask = nil
        clearClaudeReasoningStatus(clearDisplayedStatus: true)
        assistantDeltaFlushTask?.cancel()
        assistantDeltaFlushTask = nil
        pendingAssistantDelta = ""
        invalidatePendingStartup(.superseded)
        agentTask?.cancel()
        agentTask = nil
        if hasActiveCodexHookGateOperation {
            resetCodexHookGateBinding()
        }
        codexEventTask?.cancel()
        codexEventTask = nil
        codexEventTaskRunID = nil
        applyEditsApprovalSubscriptionTask?.cancel()
        applyEditsApprovalSubscriptionTask = nil
        applyEditsApprovalSubscriptionID = nil
    }

    var hasPendingCodexHookReviewRequest: Bool {
        pendingCodexHookReview != nil
    }

    var hasPendingCodexHookReviewWait: Bool {
        hasPendingCodexHookReviewRequest || codexHookReviewContinuation != nil
    }

    var hasActiveCodexHookGateOperation: Bool {
        hasPendingCodexHookReviewWait
            || codexHookGateAttemptToken != nil
            || codexHookGateDispatchOwnerToken != nil
            || !codexHookGateCoalescedContinuations.isEmpty
    }

    func finishCodexHookGateOwnerDispatch(
        token: UUID,
        succeeded: Bool
    ) {
        guard codexHookGateDispatchOwnerToken == token else { return }
        codexHookGateDispatchOwnerToken = nil
        codexHookGateActiveBinding = nil
        let continuations = Array(codexHookGateCoalescedContinuations.values)
        codexHookGateCoalescedContinuations.removeAll()
        for continuation in continuations {
            if succeeded {
                continuation.resume()
            } else {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func cancelCodexHookGateCoalescedWaiter(_ waiterID: UUID) {
        codexHookGateCoalescedContinuations.removeValue(forKey: waiterID)?
            .resume(throwing: CancellationError())
    }

    @discardableResult
    func cancelCodexHookReview() -> Bool {
        let continuation = codexHookReviewContinuation
        let coalescedContinuations = Array(codexHookGateCoalescedContinuations.values)
        guard hasActiveCodexHookGateOperation else { return false }
        codexHookReviewContinuation = nil
        codexHookGateCoalescedContinuations.removeAll()
        pendingCodexHookReview = nil
        codexHookGateAttemptToken = nil
        codexHookGateDispatchOwnerToken = nil
        continuation?.resume(throwing: CancellationError())
        for continuation in coalescedContinuations {
            continuation.resume(throwing: CancellationError())
        }
        return true
    }

    func resetCodexHookGateBinding() {
        _ = cancelCodexHookReview()
        codexHookGateInventoryFingerprint = nil
        codexHookGateActiveBinding = nil
        codexHookGateBindingMemo = nil
        codexHookGateAudit = nil
    }

    // MARK: Startup ticket

    /// Installs the head-of-line ticket for an inactive submission. Returns `nil` while another
    /// start is unresolved: that start stays the head, and the new submission keeps its FIFO
    /// behavior instead of replacing it.
    func installStartupTicketIfAbsent() -> AgentRunStartupTicket? {
        guard unresolvedStartupTicket == nil else { return nil }
        let ticket = AgentRunStartupTicket(capture: .init(
            binding: persistentSessionBindingIdentity,
            bindingTransitionGeneration: bindingTransitionGeneration,
            mcpActivationID: mcpControlContext?.activationID,
            mcpActivationGeneration: mcpControlActivationGeneration
        ))
        // A withdrawn submission's estimate goes when the withdrawal happens, not when its
        // suspended task unwinds, so a turn that starts meanwhile only finds live estimates.
        ticket.onWithdrawal = { [weak self] submissionIDs in
            self?.removeQueuedUserInputTokenEstimates(forSubmissions: submissionIDs)
        }
        ticket.onResolution = { [weak self] in
            self?.onStartAdmissionReleased?()
        }
        startupTicket = ticket
        ticket.pendingStartOwner = mcpPendingStartOwner
        mcpPendingStartOwner = nil
        return ticket
    }

    /// Admits a start no new submission is making, such as a queued follow-up, by installing its
    /// ticket. Returns `nil` while the session is not free: a run is active, another start holds a
    /// ticket, or an MCP start still preparing its dispatch owns the pending start.
    func admitStartIfFree(submissionID: UUID?) -> AgentRunStartupTicket? {
        guard !runState.isActive,
              mcpPendingStartOwner == nil,
              isSavedChatLoaded,
              let ticket = installStartupTicketIfAbsent()
        else { return nil }
        if let submissionID {
            ticket.bindOptimisticUserItem(submissionID)
        }
        return ticket
    }

    /// Whether `ticket` may still advance toward provider dispatch: it is this session's
    /// unresolved ticket and the session still presents the binding, MCP activation, and (once
    /// bound) the run attempt the ticket captured.
    func isStartupTicketCurrent(_ ticket: AgentRunStartupTicket) -> Bool {
        guard ticket.isUnresolved, startupTicket === ticket else { return false }
        let capture = ticket.capture
        guard capture.binding == persistentSessionBindingIdentity,
              capture.bindingTransitionGeneration == bindingTransitionGeneration
        else { return false }
        if let activationID = capture.mcpActivationID {
            guard mcpControlContext?.activationID == activationID,
                  mcpControlActivationGeneration == capture.mcpActivationGeneration
            else { return false }
        }
        if let ownership = ticket.ownership, activeRunOwnership != ownership {
            return false
        }
        return true
    }

    /// Invalidates the unresolved startup and withdraws its queued work. The Codex dispatch gate
    /// ignores task cancellation, so the gate tickets of the head and its registered followers are
    /// cancelled explicitly. Followers go first: cancelling the head's serving ticket advances the
    /// gate and would otherwise hand the turn to a follower that is about to be cancelled.
    ///
    /// The MCP pending-start flag is cleared only while the MCP activation the ticket captured is
    /// still current, because then the flag was raised for this start, which will now not run. A
    /// newer activation raises its own flag, and that flag survives.
    @discardableResult
    func invalidatePendingStartup(_ resolution: AgentRunStartupTicket.Phase) -> AgentRunStartupTicket? {
        guard let ticket = unresolvedStartupTicket, ticket.resolve(resolution) else { return nil }
        if ticket.capture.mcpActivationGeneration == mcpControlActivationGeneration {
            mcpFollowUpRunPending = false
        }
        ticket.task?.cancel()
        ticket.followerTasks.forEach { $0.cancel() }
        for followerTicket in ticket.followerDispatchGateTickets {
            codexDispatchSerialGate.cancel(followerTicket)
        }
        if let headTicket = ticket.dispatchGateTicket {
            codexDispatchSerialGate.cancel(headTicket)
        }
        return ticket
    }

    /// The run ID reserved by the unresolved start bound to the current attempt, if any.
    var reservedRunIDForCurrentStartupAttempt: UUID? {
        guard let ticket = unresolvedStartupTicket,
              let ownership = ticket.ownership,
              ownership == activeRunOwnership
        else { return nil }
        return ticket.reservedRunID
    }

    /// Drops the notes about undelivered `agent_run` messages for a run that doesn't continue the
    /// one they are about. A queued follow-up, or a turn Claude Code starts by itself, does continue
    /// it: a caller waiting when a queued follow-up begins, or one that first asks after that, gets
    /// the new attempt's result, so the notes have to be in it.
    func clearUndeliveredAgentRunNotes(unlessContinuedBy epoch: AgentRunTurnEpoch?) {
        if epoch?.transitionKind != .relatedFollowUp {
            undeliveredAgentRunNotes.removeAll()
        }
    }

    /// Claims ownership for a start that is being settled before any runner claimed it, whether
    /// cancelled or rejected, under the start's own run identity rather than the previous run's.
    func beginRunAttemptForUnclaimedStartup(_ ticket: AgentRunStartupTicket, source: String) -> AgentRunOwnership {
        let runID = claimStartupRunID(for: ticket)
        let ownership = beginRunAttempt(source: source, takesCurrentEpoch: false)
        ticket.bindOwnership(ownership, runID: runID)
        return ownership
    }

    /// Installs the start's reserved run ID unless a live runtime already runs under an installed
    /// ID. A warm Codex controller's MCP policy, routed connection, and live-turn correlation are
    /// keyed by its ID, and other providers' runners install their fresh ID before beginning the
    /// attempt, so in those cases the start adopts the installed ID.
    private func claimStartupRunID(for ticket: AgentRunStartupTicket) -> UUID? {
        if ticket.ownership == nil,
           runID == nil || (selectedAgent == .codexExec && codexController == nil)
        {
            installRunID(ticket.reservedRunID)
        }
        return runID
    }

    @discardableResult
    func beginPersistentBindingTransition() -> UInt64 {
        bindingTransitionGeneration &+= 1
        bindingTransitionInProgress = true
        // Terminal commit revisions are scoped to the binding captured by
        // their run ownership. A rebind must not carry that runtime-only
        // classification or publication result into another session.
        runLifecycle.invalidateTerminalRevisionForBindingTransition()
        authoritativeHydratedBinding = nil
        authoritativeHydratedBindingTransitionGeneration = nil
        return bindingTransitionGeneration
    }

    /// Installs the link, and with it whether the session holds the linked chat. A link to a saved
    /// chat starts unloaded, so nothing saves over the chat before it's read. No link, or a
    /// session whose ID was just created (`isNewSession`), has no saved chat to read.
    func installPersistentSessionBinding(
        _ binding: AgentPersistentSessionBindingIdentity?,
        isNewSession: Bool = false
    ) {
        precondition(binding == nil || binding?.tabID == tabID)
        if binding == nil || binding != persistentSessionBindingIdentity {
            persistedSourceFileURL = nil
            savedUnsentMessage = nil
            savedModelRaw = nil
        }
        let oldSessionID = activeAgentSessionID
        persistentSessionBindingIdentity = binding
        if oldSessionID != binding?.sessionID {
            chatInOtherWindow = nil
            AgentSavedChats.shared.replaceLink(of: self, from: oldSessionID, to: binding?.sessionID)
        }
        hasLoadedPersistedState = binding == nil || isNewSession
        autoEditChoiceWhileUnloaded = nil
        bindingTransitionInProgress = false
        onStartAdmissionReleased?()
    }

    func finishPersistentBindingTransition(generation: UInt64) {
        guard bindingTransitionGeneration == generation, bindingTransitionInProgress else { return }
        bindingTransitionInProgress = false
        onStartAdmissionReleased?()
    }

    func markCurrentBindingHydrated() {
        guard hasLoadedPersistedState, !bindingTransitionInProgress else { return }
        authoritativeHydratedBinding = persistentSessionBindingIdentity
        authoritativeHydratedBindingTransitionGeneration = bindingTransitionGeneration
    }

    func clearCurrentBindingHydration() {
        authoritativeHydratedBinding = nil
        authoritativeHydratedBindingTransitionGeneration = nil
    }

    var hasBindingBlockingInteraction: Bool {
        waitingPrompt != nil
            || instructionContinuation != nil
            || pendingAskUser != nil
            || pendingUserInputRequest != nil
            || pendingApproval != nil
            || hasActiveCodexHookGateOperation
            || pendingPermissionsRequest != nil
            || pendingMCPElicitationRequest != nil
            || pendingApplyEditsReview != nil
            || pendingWorktreeMergeReview != nil
            || !queuedUserInputRequests.isEmpty
            || !queuedMCPElicitationRequests.isEmpty
            || !queuedApprovalRequests.isEmpty
    }

    func dismissClaudeApproval(requestID: String) -> Bool {
        guard pendingApproval?.requestID == .claudeControl(requestID) else { return false }
        pendingApproval = nil
        if runState == .waitingForApproval {
            clearClaudeReasoningStatus(clearDisplayedStatus: true)
            setRunningStatus("Thinking…", source: .transport)
            runState = .running
        }
        return true
    }

    /// Abandoning approvals drops the queue with the pending one; otherwise a queued request could
    /// be promoted after the run that issued it was cleared.
    func clearApprovalRequests() {
        pendingApproval = nil
        queuedApprovalRequests.removeAll()
    }

    /// Whether the saved chat of the current link failed to load. Only a new link or an applied
    /// payload retires the failure. Starting another load doesn't, so a Retry that finds the file
    /// moved aside still reports the failure. Items the session gains or loses meanwhile, such as an
    /// error row or Clear Chat, don't either: the saved chat is still on disk and unread.
    var hasCurrentRestorationFailure: Bool {
        restorationFailureBinding != nil && restorationFailureBinding == persistentSessionBindingIdentity
    }

    func recordRestorationFailure() {
        restorationFailureBinding = persistentSessionBindingIdentity
    }

    func clearRestorationFailure() {
        restorationFailureBinding = nil
    }

    /// Whether the session holds its saved chat, or has none. Until it does, it holds less than
    /// the chat's file, so nothing may save it over the file.
    var canBeSaved: Bool {
        persistentSessionBindingIdentity == nil || hasLoadedPersistedState
    }

    /// Whether a turn may start in the session. Not while another window takes the chat.
    var isSavedChatLoaded: Bool {
        canBeSaved && lettingGo == nil
    }

    /// Whether the saved chat still has to load. A Retry counts, but a failed load without one doesn't.
    var isSavedChatLoading: Bool {
        !canBeSaved && (persistedLoadTask != nil || !hasCurrentRestorationFailure)
    }

    /// Whether there are edits that can only be saved once the chat has loaded.
    var hasEditsWaitingForLoad: Bool {
        needsSave && isSavedChatLoading
    }

    /// Why an operation that needs the saved chat can't run, or nil when it's loaded. The callers
    /// decide once a load has ended, so a current failure means the load they waited for failed.
    var savedChatNotLoadedMessage: String? {
        guard !isSavedChatLoaded else { return nil }
        if let use = lettingGo == nil ? chatInOtherWindow : .open {
            return use.message
        }
        return hasCurrentRestorationFailure ? Self.savedChatLoadFailedMessage : Self.savedChatLoadingMessage
    }

    static let savedChatLoadFailedMessage = "This saved conversation could not be loaded. Retry loading it or start a new chat. Its saved file has not been changed."
    static let savedChatLoadingMessage = "Wait for this session to finish loading."

    func persistentBindingTransitionToken() -> AgentModeViewModel.PersistentBindingTransitionToken {
        AgentModeViewModel.PersistentBindingTransitionToken(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(self),
            binding: persistentSessionBindingIdentity,
            transitionGeneration: bindingTransitionGeneration,
            sourceItemsRevision: sourceItemsRevision
        )
    }

    #if DEBUG
        /// By default the session counts as holding the linked chat, as a live chat does. Pass
        /// `isNewSession: false` for a link to a saved chat the session hasn't loaded.
        func testInstallPersistentSessionBinding(sessionID: UUID?, isNewSession: Bool = true) {
            _ = beginPersistentBindingTransition()
            installPersistentSessionBinding(
                sessionID.map { AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: $0) },
                isNewSession: isNewSession
            )
        }
    #endif

    func installRunAttemptTerminalResources(
        ownership: AgentRunOwnership,
        prepare: @escaping AgentRunAttemptTerminalResources.Prepare
    ) {
        runLifecycle.installTerminalResources(ownership: ownership, prepare: prepare)
    }

    func claimRunAttemptTerminalTeardown(
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState
    ) -> AgentRunAttemptTerminalResources.Teardown? {
        runLifecycle.claimTerminalTeardown(ownership: ownership, terminalState: terminalState)
    }

    /// - Parameter takesCurrentEpoch: whether the attempt runs under the current epoch when none was
    ///   prepared for it. An attempt without a turn of its own, such as a cancelled start or a
    ///   `/compact`, passes false, or it would end an epoch that already has its run's result.
    @discardableResult
    func beginRunAttempt(
        source: String,
        attemptID: UUID = UUID(),
        takesCurrentEpoch: Bool = true
    ) -> AgentRunOwnership {
        claudeProviderOutputBoundary = nil
        claudeLiveSuccessorTurnIDs.removeAll()
        claudeSupersedingHostTurnIDs.removeAll()
        // Host-specific responsibilities stay here: Codex routing resets and
        // exactly-once MCP prepared-epoch consumption. The neutral attempt
        // initialization (terminal-state reset + tracker begin) is delegated
        // to the facade, which preserves the installed run ID.
        codexAuthoritativeActiveTurn = nil
        codexAnonymousActiveTurn = nil
        codexRoutingObservedTurnID = nil
        codexPendingSteerLifecycleReconciliation = nil
        var turnEpoch: AgentRunTurnEpoch?
        let latestEpoch = mcpControlContext?.preparedEpoch ?? mcpControlContext?.currentEpoch
        if var context = mcpControlContext {
            turnEpoch = context.preparedEpoch ?? (takesCurrentEpoch ? context.currentEpoch : nil)
            if context.preparedEpoch != nil {
                context.preparedEpoch = nil
                mcpControlContext = context
            }
        }
        clearUndeliveredAgentRunNotes(unlessContinuedBy: latestEpoch)
        let ownership = runLifecycle.beginAttempt(
            context: .init(
                tabID: tabID,
                persistentSessionID: activeAgentSessionID,
                persistentBindingGeneration: persistentSessionBindingIdentity?.generation,
                bindingTransitionGeneration: bindingTransitionGeneration,
                turnEpoch: turnEpoch
            ),
            attemptID: attemptID
        )
        if let ticket = unresolvedStartupTicket,
           ticket.phase == .dispatching,
           ticket.ownership == nil
        {
            ticket.bindOwnership(ownership, runID: claimStartupRunID(for: ticket))
        }
        #if DEBUG
            AgentModePerfDiagnostics.increment("run.lifecycle.attempt.started")
            AgentModePerfDiagnostics.increment("run.lifecycle.attempt.started.source.\(source)")
            AgentModePerfDiagnostics.event(
                "run.lifecycle.attemptStarted",
                tabID: tabID,
                fields: [
                    "source": source,
                    "attemptID": AgentModePerfDiagnostics.shortID(ownership.attemptID),
                    "bindingGeneration": AgentModePerfDiagnostics.shortID(ownership.binding.generation),
                    "persistentBindingGeneration": AgentModePerfDiagnostics.shortID(ownership.binding.persistentBindingGeneration),
                    "bindingTransitionGeneration": String(ownership.binding.bindingTransitionGeneration),
                    "persistentSessionID": AgentModePerfDiagnostics.shortID(ownership.binding.persistentSessionID)
                ]
            )
        #endif
        return ownership
    }

    func isCurrentRunAttempt(_ ownership: AgentRunOwnership, expectedRunID: UUID? = nil) -> Bool {
        runLifecycle.isCurrentAttempt(ownership, expectedRunID: expectedRunID)
    }

    func isCurrentRunAttemptForCurrentBinding(
        _ ownership: AgentRunOwnership,
        expectedRunID: UUID? = nil
    ) -> Bool {
        guard isCurrentRunAttempt(ownership, expectedRunID: expectedRunID) else { return false }
        return ownership.binding.tabID == tabID
            && ownership.binding.persistentSessionID == activeAgentSessionID
            && ownership.binding.persistentBindingGeneration == persistentSessionBindingIdentity?.generation
            && ownership.binding.bindingTransitionGeneration == bindingTransitionGeneration
            && !bindingTransitionInProgress
    }

    @discardableResult
    func recordRunProgress(
        ownership: AgentRunOwnership,
        kind: AgentRunLivenessSignalKind,
        stage: AgentRunLifecycleStage,
        retryIntent: AgentRunRetryIntent = .none,
        timestampUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> AgentRunProgressAcceptance {
        let result = runLifecycle.recordProgress(
            ownership: ownership,
            kind: kind,
            stage: stage,
            retryIntent: retryIntent,
            timestampUptimeNanoseconds: timestampUptimeNanoseconds
        )
        recordRunProgressDiagnostic(result, kind: kind, stage: stage)
        return result
    }

    @discardableResult
    func acceptRunProgress(_ signal: AgentRunProgressSignal) -> AgentRunProgressAcceptance {
        let result = runLifecycle.acceptProgress(signal)
        recordRunProgressDiagnostic(result, kind: signal.kind, stage: signal.stage)
        return result
    }

    @discardableResult
    func endRunAttempt(ifCurrent ownership: AgentRunOwnership, source: String) -> Bool {
        guard runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endCurrentRunAttempt(source: String) -> Bool {
        guard let ownership = activeRunOwnership, runLifecycle.endAttempt(ifCurrent: ownership) else { return false }
        recordRunAttemptEnded(ownership, source: source)
        return true
    }

    @discardableResult
    func endRunAttempt(ifCurrentAttemptID attemptID: UUID, source: String) -> Bool {
        guard let ownership = activeRunOwnership, ownership.attemptID == attemptID else { return false }
        return endRunAttempt(ifCurrent: ownership, source: source)
    }

    private func recordRunAttemptEnded(_ ownership: AgentRunOwnership, source: String) {
        #if DEBUG
            AgentModePerfDiagnostics.increment("run.lifecycle.attempt.ended")
            AgentModePerfDiagnostics.increment("run.lifecycle.attempt.ended.source.\(source)")
            AgentModePerfDiagnostics.event(
                "run.lifecycle.attemptEnded",
                tabID: tabID,
                fields: [
                    "source": source,
                    "attemptID": AgentModePerfDiagnostics.shortID(ownership.attemptID)
                ]
            )
        #endif
    }

    private func recordRunProgressDiagnostic(
        _ result: AgentRunProgressAcceptance,
        kind: AgentRunLivenessSignalKind,
        stage: AgentRunLifecycleStage
    ) {
        #if DEBUG
            switch result {
            case .accepted:
                if kind == .stageTransition {
                    AgentModePerfDiagnostics.increment("run.lifecycle.stage.\(stage.rawValue)", tabID: tabID)
                }
            case let .rejected(reason):
                AgentModePerfDiagnostics.increment("run.lifecycle.progress.rejected.\(reason.rawValue)", tabID: tabID)
                AgentModePerfDiagnostics.event(
                    "run.lifecycle.progressRejected",
                    tabID: tabID,
                    fields: ["reason": reason.rawValue, "kind": kind.rawValue, "stage": stage.rawValue]
                )
            }
        #endif
    }

    @discardableResult
    func setRunningStatus(_ text: String?, source: RunningStatusSource?) -> Bool {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (normalized?.isEmpty == false) ? normalized : nil
        let normalizedSource = value == nil ? nil : source
        guard runningStatusText != value || runningStatusSource != normalizedSource else { return false }
        runningStatusText = value
        runningStatusSource = normalizedSource
        return true
    }

    @discardableResult
    func clearClaudeReasoningStatus(clearDisplayedStatus: Bool = true) -> Bool {
        claudeReasoningStatusBuffer = ""
        claudeReasoningStatusPendingText = nil
        claudeReasoningStatusFlushTask?.cancel()
        claudeReasoningStatusFlushTask = nil
        guard clearDisplayedStatus, runningStatusSource == .reasoning else { return false }
        return setRunningStatus(nil, source: nil)
    }

    var shouldSurfaceInteractionsInUI: Bool {
        true
    }

    var uiWaitingPrompt: String? {
        shouldSurfaceInteractionsInUI ? waitingPrompt : nil
    }

    var uiPendingAskUser: AgentAskUserPendingState? {
        shouldSurfaceInteractionsInUI ? pendingAskUser : nil
    }

    var uiPendingUserInputRequest: AgentRequestUserInputRequest? {
        shouldSurfaceInteractionsInUI ? pendingUserInputRequest : nil
    }

    var uiPendingApproval: AgentApprovalRequest? {
        shouldSurfaceInteractionsInUI ? pendingApproval : nil
    }

    var uiPendingCodexHookReview: AgentCodexHookReviewRequest? {
        shouldSurfaceInteractionsInUI ? pendingCodexHookReview : nil
    }

    var uiPendingPermissionsRequest: AgentPermissionsRequest? {
        shouldSurfaceInteractionsInUI ? pendingPermissionsRequest : nil
    }

    var uiPendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        shouldSurfaceInteractionsInUI ? pendingMCPElicitationRequest : nil
    }

    var uiPendingApplyEditsReview: PendingApplyEditsReview? {
        shouldSurfaceInteractionsInUI ? pendingApplyEditsReview : nil
    }

    var uiPendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        shouldSurfaceInteractionsInUI ? pendingWorktreeMergeReview : nil
    }

    struct ToolCorrelationScanResult {
        let indices: [Int]
        let scannedItemCount: Int

        var lastIndex: Int? {
            indices.last
        }
    }

    private enum ToolCorrelationBoundary: Equatable {
        case start
        case after(itemID: UUID, sequenceIndex: Int)
    }

    private struct ToolCorrelationIndexes: Equatable {
        var activeTurnBoundary: ToolCorrelationBoundary = .start
        var activeTurnStartIndex: Int = 0
        var itemIndicesByInvocationID: [UUID: Set<Int>] = [:]
        var itemIndicesBySignature: [String: Set<Int>] = [:]
        var pendingCallIndicesBySignature: [String: Set<Int>] = [:]
        var nilInvocationItemIndicesByName: [String: Set<Int>] = [:]
    }

    static func normalizedToolCorrelationName(_ toolName: String?) -> String {
        let normalized = MCPIntegrationHelper.normalizedRepoPromptToolName(toolName ?? "")
        if !normalized.isEmpty {
            return normalized
        }
        return toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    static func canonicalToolInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        let normalizedToolName = normalizedToolCorrelationName(toolName)
        let normalizedArgs: String = {
            guard let raw = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  JSONSerialization.isValidJSONObject(object),
                  let canonicalData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let canonical = String(data: canonicalData, encoding: .utf8)
            else {
                return argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            return canonical
        }()
        return "\(normalizedToolName)|\(normalizedArgs)"
    }

    func indexedToolItemIndices(invocationID: UUID) -> [Int] {
        sortedValidToolItemIndices(toolCorrelationIndexes.itemIndicesByInvocationID[invocationID] ?? [])
    }

    func indexedToolItemIndices(signature: String, pendingCallsOnly: Bool = false) -> [Int] {
        let indices = pendingCallsOnly
            ? toolCorrelationIndexes.pendingCallIndicesBySignature[signature] ?? []
            : toolCorrelationIndexes.itemIndicesBySignature[signature] ?? []
        return sortedValidToolItemIndices(indices)
    }

    func indexedNilInvocationToolItemIndices(normalizedToolName: String) -> [Int] {
        sortedValidToolItemIndices(
            toolCorrelationIndexes.nilInvocationItemIndicesByName[normalizedToolName] ?? []
        )
    }

    func activeTurnToolItemIndices(
        where predicate: (AgentChatItem) -> Bool
    ) -> ToolCorrelationScanResult {
        var matches: [Int] = []
        var scannedItemCount = 0
        guard toolCorrelationIndexes.activeTurnStartIndex < items.endIndex else {
            return ToolCorrelationScanResult(indices: [], scannedItemCount: 0)
        }
        for index in stride(
            from: items.index(before: items.endIndex),
            through: toolCorrelationIndexes.activeTurnStartIndex,
            by: -1
        ) {
            scannedItemCount += 1
            if predicate(items[index]) {
                matches.append(index)
            }
        }
        matches.reverse()
        return ToolCorrelationScanResult(indices: matches, scannedItemCount: scannedItemCount)
    }

    private func sortedValidToolItemIndices(_ indices: Set<Int>) -> [Int] {
        indices.lazy
            .filter { index in
                self.items.indices.contains(index)
                    && index >= self.toolCorrelationIndexes.activeTurnStartIndex
                    && Self.isToolCorrelationItem(self.items[index])
            }
            .sorted()
    }

    private static func isToolCorrelationItem(_ item: AgentChatItem) -> Bool {
        item.kind == .toolCall || item.kind == .toolResult
    }

    private func syncNextSequenceIndexFromItems() {
        let maxSequenceIndex = items.map(\.sequenceIndex).max() ?? -1
        nextSequenceIndex = max(nextSequenceIndex, maxSequenceIndex + 1)
    }

    private enum SourceItemsDispatch {
        case silent
        case notify(AgentModeViewModel.SourceItemsMutation)
    }

    private func commitSourceItems(
        _ newItems: [AgentChatItem],
        dispatch: SourceItemsDispatch,
        diagnosticContext: String
    ) {
        let repairedItems = repairedSourceItems(newItems, diagnosticContext: diagnosticContext)
        suppressSourceItemsChanged = true
        items = repairedItems
        suppressSourceItemsChanged = false
        rebuildSourceItemDerivedState()
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        if case let .notify(mutation) = dispatch {
            onSourceItemsChanged?(self, mutation)
        }
    }

    private func repairedSourceItems(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> [AgentChatItem] {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        if repair.didRepair {
            AgentSourceItemIDRepair.logDiagnostics(
                repair.diagnostics,
                context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
            )
        }
        return repair.items
    }

    @discardableResult
    private func repairStoredSourceItemsIfNeeded(diagnosticContext: String) -> Bool {
        let repairedItems = repairedSourceItems(items, diagnosticContext: diagnosticContext)
        guard repairedItems != items else { return false }
        suppressSourceItemsChanged = true
        items = repairedItems
        suppressSourceItemsChanged = false
        return true
    }

    @discardableResult
    private func commitRepairedSourceItemsIfNeeded(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> Bool {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        guard repair.didRepair else { return false }
        AgentSourceItemIDRepair.logDiagnostics(
            repair.diagnostics,
            context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
        )
        commitSourceItems(
            repair.items,
            dispatch: .notify(.structural),
            diagnosticContext: "\(diagnosticContext).commit"
        )
        return true
    }

    private func rebuildSourceItemDerivedState() {
        repairStoredSourceItemsIfNeeded(diagnosticContext: "rebuildSourceItemDerivedState")
        syncNextSequenceIndexFromItems()
        liveItemIDs = Set(items.map(\.id))
        replaceEphemeralToolResultPayloadMap(
            AgentModeViewModel.rebuildEphemeralToolResultPayloadMap(
                from: items,
                diagnosticContext: "tab_session tab_id=\(tabID.uuidString) rebuildSourceItemDerivedState"
            ),
            liveItemIDs: liveItemIDs
        )
        rebuildToolCorrelationIndexes()
        assertSourceItemDerivedStateIsConsistent()
    }

    private func rebuildToolCorrelationIndexes() {
        let activeTurnBoundaryOverride = runState.isActive ? toolCorrelationIndexes.activeTurnBoundary : nil
        toolCorrelationIndexes = Self.makeToolCorrelationIndexes(
            for: items,
            activeTurnBoundaryOverride: activeTurnBoundaryOverride
        )
    }

    private static func makeToolCorrelationIndexes(
        for items: [AgentChatItem],
        activeTurnBoundaryOverride: ToolCorrelationBoundary? = nil
    ) -> ToolCorrelationIndexes {
        var indexes = ToolCorrelationIndexes()
        let boundary: ToolCorrelationBoundary = if let activeTurnBoundaryOverride {
            activeTurnBoundaryOverride
        } else if let lastUserIndex = items.lastIndex(where: { $0.kind == .user }) {
            .after(
                itemID: items[lastUserIndex].id,
                sequenceIndex: items[lastUserIndex].sequenceIndex
            )
        } else {
            .start
        }
        indexes.activeTurnBoundary = boundary
        indexes.activeTurnStartIndex = resolvedToolCorrelationStartIndex(for: items, boundary: boundary)
        guard indexes.activeTurnStartIndex < items.endIndex else { return indexes }
        for index in indexes.activeTurnStartIndex ..< items.endIndex {
            addToolCorrelationItem(items[index], at: index, to: &indexes)
        }
        return indexes
    }

    private static func resolvedToolCorrelationStartIndex(
        for items: [AgentChatItem],
        boundary: ToolCorrelationBoundary
    ) -> Int {
        switch boundary {
        case .start:
            return items.startIndex
        case let .after(itemID, sequenceIndex):
            if let anchorIndex = items.firstIndex(where: { $0.id == itemID }) {
                return items.index(after: anchorIndex)
            }
            return items.firstIndex(where: { $0.sequenceIndex > sequenceIndex }) ?? items.endIndex
        }
    }

    private static func addToolCorrelationItem(
        _ item: AgentChatItem,
        at index: Int,
        to indexes: inout ToolCorrelationIndexes
    ) {
        guard isToolCorrelationItem(item), index >= indexes.activeTurnStartIndex else { return }
        if let invocationID = item.toolInvocationID {
            indexes.itemIndicesByInvocationID[invocationID, default: []].insert(index)
        }
        let signature = canonicalToolInvocationSignature(
            toolName: item.toolName,
            argsJSON: item.toolArgsJSON
        )
        indexes.itemIndicesBySignature[signature, default: []].insert(index)
        if item.kind == .toolCall {
            indexes.pendingCallIndicesBySignature[signature, default: []].insert(index)
        }
        if item.toolInvocationID == nil {
            let normalizedName = normalizedToolCorrelationName(item.toolName)
            indexes.nilInvocationItemIndicesByName[normalizedName, default: []].insert(index)
        }
    }

    private static func removeToolCorrelationItem(
        _ item: AgentChatItem,
        at index: Int,
        from indexes: inout ToolCorrelationIndexes
    ) {
        guard isToolCorrelationItem(item), index >= indexes.activeTurnStartIndex else { return }
        if let invocationID = item.toolInvocationID {
            remove(index, from: &indexes.itemIndicesByInvocationID, key: invocationID)
        }
        let signature = canonicalToolInvocationSignature(
            toolName: item.toolName,
            argsJSON: item.toolArgsJSON
        )
        remove(index, from: &indexes.itemIndicesBySignature, key: signature)
        if item.kind == .toolCall {
            remove(index, from: &indexes.pendingCallIndicesBySignature, key: signature)
        }
        if item.toolInvocationID == nil {
            let normalizedName = normalizedToolCorrelationName(item.toolName)
            remove(index, from: &indexes.nilInvocationItemIndicesByName, key: normalizedName)
        }
    }

    private static func remove<Key: Hashable>(
        _ index: Int,
        from map: inout [Key: Set<Int>],
        key: Key
    ) {
        guard var indices = map[key] else { return }
        indices.remove(index)
        map[key] = indices.isEmpty ? nil : indices
    }

    private func updateToolCorrelationIndexes(
        previousItem: AgentChatItem,
        updatedItem: AgentChatItem,
        at index: Int
    ) {
        guard previousItem.kind != .user, updatedItem.kind != .user else {
            rebuildToolCorrelationIndexes()
            return
        }
        Self.removeToolCorrelationItem(previousItem, at: index, from: &toolCorrelationIndexes)
        Self.addToolCorrelationItem(updatedItem, at: index, to: &toolCorrelationIndexes)
    }

    private func appendToolCorrelationIndexes(for item: AgentChatItem, at index: Int) {
        if item.kind == .user {
            guard !runState.isActive else { return }
            toolCorrelationIndexes = ToolCorrelationIndexes(
                activeTurnBoundary: .after(itemID: item.id, sequenceIndex: item.sequenceIndex),
                activeTurnStartIndex: index + 1
            )
            return
        }
        Self.addToolCorrelationItem(item, at: index, to: &toolCorrelationIndexes)
    }

    private func reconcileIncrementalEphemeralPayload(
        previousItem: AgentChatItem?,
        updatedItem: AgentChatItem?
    ) {
        if let previousItem, previousItem.id != updatedItem?.id {
            liveItemIDs.remove(previousItem.id)
            setEphemeralToolResultPayload(nil, for: previousItem.id)
        }
        guard let updatedItem else { return }
        liveItemIDs.insert(updatedItem.id)
        refreshEphemeralPayload(for: updatedItem)
    }

    private func refreshEphemeralPayload(for item: AgentChatItem) {
        if let retainedPayload = AgentToolResultPersistencePolicy.retainedEphemeralRawPayload(for: item) {
            setEphemeralToolResultPayload(retainedPayload, for: item.id)
        } else {
            setEphemeralToolResultPayload(nil, for: item.id)
        }
    }

    func replaceEphemeralToolResultPayloadMap(_ payloadByItemID: [UUID: String], liveItemIDs: Set<UUID>) {
        let filteredPayloadByItemID = payloadByItemID.filter { itemID, payload in
            liveItemIDs.contains(itemID) && !payload.isEmpty
        }
        let previousPayloadByItemID = ephemeralToolResultPayloadByItemID
        ephemeralToolResultPayloadByItemID = filteredPayloadByItemID
        for itemID in Set(previousPayloadByItemID.keys).union(filteredPayloadByItemID.keys) {
            guard previousPayloadByItemID[itemID] != filteredPayloadByItemID[itemID] else { continue }
            if filteredPayloadByItemID[itemID] != nil {
                ephemeralToolResultPayloadRevisionByItemID[itemID] = consumeNextEphemeralToolResultPayloadRevision()
            } else {
                ephemeralToolResultPayloadRevisionByItemID.removeValue(forKey: itemID)
            }
        }
        pruneEphemeralToolResultPayloadRevisions(liveItemIDs: liveItemIDs)
    }

    private func setEphemeralToolResultPayload(_ payload: String?, for itemID: UUID) {
        let retainedPayload = payload.flatMap { $0.isEmpty ? nil : $0 }
        let previousPayload = ephemeralToolResultPayloadByItemID[itemID]
        guard previousPayload != retainedPayload else { return }
        if let retainedPayload {
            ephemeralToolResultPayloadByItemID[itemID] = retainedPayload
            ephemeralToolResultPayloadRevisionByItemID[itemID] = consumeNextEphemeralToolResultPayloadRevision()
        } else {
            ephemeralToolResultPayloadByItemID.removeValue(forKey: itemID)
            ephemeralToolResultPayloadRevisionByItemID.removeValue(forKey: itemID)
        }
    }

    private func consumeNextEphemeralToolResultPayloadRevision() -> Int {
        let revision = nextEphemeralToolResultPayloadRevision
        nextEphemeralToolResultPayloadRevision &+= 1
        return revision
    }

    private func pruneEphemeralToolResultPayloadRevisions(liveItemIDs: Set<UUID>) {
        ephemeralToolResultPayloadRevisionByItemID = ephemeralToolResultPayloadRevisionByItemID.filter {
            liveItemIDs.contains($0.key) && ephemeralToolResultPayloadByItemID[$0.key] != nil
        }
    }

    private func finishIncrementalSourceItemsMutation(
        _ mutation: AgentModeViewModel.SourceItemsMutation
    ) {
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        onSourceItemsChanged?(self, mutation)
    }

    #if DEBUG
        func testAssertSourceItemDerivedStateIsConsistent() {
            assertSourceItemDerivedStateIsConsistent()
        }
    #endif

    private func assertSourceItemDerivedStateIsConsistent(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            assert(liveItemIDs == Set(items.map(\.id)), "live item ID index desynchronized", file: file, line: line)
            assert(items.count == liveItemIDs.count, "duplicate live item IDs detected", file: file, line: line)
            assert(
                ephemeralToolResultPayloadByItemID.keys.allSatisfy { liveItemIDs.contains($0) },
                "ephemeral payload map contains non-live item IDs",
                file: file,
                line: line
            )
            assert(
                toolCorrelationIndexes == Self.makeToolCorrelationIndexes(
                    for: items,
                    activeTurnBoundaryOverride: runState.isActive ? toolCorrelationIndexes.activeTurnBoundary : nil
                ),
                "tool correlation index desynchronized",
                file: file,
                line: line
            )
        #endif
    }

    @discardableResult
    func mutateItemsBatch(
        mutation: AgentModeViewModel.SourceItemsMutation = .structural,
        touchActivity: Bool = true,
        _ body: (inout [AgentChatItem]) -> Void
    ) -> Bool {
        let previousItems = items
        var updatedItems = previousItems
        body(&updatedItems)
        guard updatedItems != previousItems else { return false }
        commitSourceItems(
            updatedItems,
            dispatch: .notify(mutation),
            diagnosticContext: "mutateItemsBatch"
        )
        if touchActivity {
            lastActivityAt = Date()
        }
        isDirty = true
        return true
    }

    enum SilentItemReplacementReason: String {
        case persistedSessionHydration
        case pendingToolFinalizationRepair
        case retentionCompaction
        case codexCommandStatusReconciliation
        case routeActivation
        case clearedChat
        case stressHarnessReset
        case testOverride
    }

    func setItemsSilently(_ items: [AgentChatItem], reason: SilentItemReplacementReason) {
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitSessionItemsReplacement(.init(
                    reason: reason.rawValue,
                    previousItemCount: self.items.count,
                    newItemCount: items.count,
                    isEqual: self.items == items,
                    previousSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(self.items),
                    newSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(items)
                ))
            }
        #endif
        commitSourceItems(
            items,
            dispatch: .silent,
            diagnosticContext: "setItemsSilently reason=\(reason.rawValue)"
        )
        pendingSourceItemsMutationSummary = nil
        pendingDerivedTranscriptRefreshReason = nil
        derivedTranscriptRefreshGeneration &+= 1
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
    }

    @discardableResult
    func replaceItemSilentlyForRetentionCompaction(
        at index: Int,
        with compactedItem: AgentChatItem,
        retainedRawPayload: String
    ) -> Bool {
        guard items.indices.contains(index) else { return false }
        let previousItem = items[index]
        guard previousItem.id == compactedItem.id,
              previousItem != compactedItem,
              ephemeralToolResultPayloadByItemID[previousItem.id] == retainedRawPayload
        else {
            return false
        }

        suppressSourceItemsChanged = true
        items[index] = compactedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, compactedItem.sequenceIndex + 1)
        updateToolCorrelationIndexes(
            previousItem: previousItem,
            updatedItem: compactedItem,
            at: index
        )
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        #if DEBUG
            test_incrementalRetentionCompactionCount += 1
        #endif
        assertSourceItemDerivedStateIsConsistent()
        return true
    }

    /// Compact any summary-only tool-result items in place and align
    /// `ephemeralToolResultPayloadByItemID` with the resulting live items.
    ///
    /// Used by captured-transcript apply paths so that when a stale captured
    /// presentation cannot be layered on top of newer live source items the
    /// live `toolResultJSON` is still reduced to its sanitized form (where
    /// policy requires it), the payload map only contains entries keyed by
    /// live item IDs, and stale payload entries for removed items are
    /// pruned. Mirrors the ephemeral-payload invariants that normal
    /// `AgentTabSession` mutation helpers preserve via `reconcileEphemeralPayloadMap`.
    func compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap() {
        if repairStoredSourceItemsIfNeeded(diagnosticContext: "compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap") {
            rebuildSourceItemDerivedState()
        }
        var alignedItems: [AgentChatItem] = []
        alignedItems.reserveCapacity(items.count)
        var alignedMap: [UUID: String] = [:]
        var itemsDidMutate = false
        for item in items {
            guard
                item.kind == .toolResult,
                let sanitized = AgentToolResultPersistencePolicy.sanitizedToolResult(for: item),
                sanitized.shouldRetainEphemeralRawPayload
            else {
                alignedItems.append(item)
                continue
            }
            let freshRetainedPayload: String? = {
                let raw = item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let persisted = sanitized.resultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !raw.isEmpty,
                      raw != persisted,
                      !AgentTranscriptToolNormalizer.isSummaryOnly(raw: raw)
                else {
                    return nil
                }
                return raw
            }()
            let existingRetainedPayload: String? = {
                let payload = ephemeralToolResultPayloadByItemID[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !payload.isEmpty else { return nil }
                return payload
            }()
            var compactedItem = item
            if compactedItem.toolResultJSON != sanitized.resultJSON {
                compactedItem.toolResultJSON = sanitized.resultJSON
                itemsDidMutate = true
            }
            if compactedItem.text != sanitized.text {
                compactedItem.text = sanitized.text
                itemsDidMutate = true
            }
            if compactedItem.toolIsError != sanitized.toolIsError {
                compactedItem.toolIsError = sanitized.toolIsError
                itemsDidMutate = true
            }
            alignedItems.append(compactedItem)
            if let retainedPayload = freshRetainedPayload ?? existingRetainedPayload {
                alignedMap[compactedItem.id] = retainedPayload
            }
        }
        if itemsDidMutate {
            sourceItemsRevision &+= 1
            derivedTranscriptSyncState = nil
            suppressSourceItemsChanged = true
            items = alignedItems
            suppressSourceItemsChanged = false
            syncNextSequenceIndexFromItems()
            liveItemIDs = Set(alignedItems.map(\.id))
            rebuildToolCorrelationIndexes()
        }
        replaceEphemeralToolResultPayloadMap(alignedMap, liveItemIDs: liveItemIDs)
        assertSourceItemDerivedStateIsConsistent()
    }

    func clearDerivedTranscriptCaches() {
        transcript = .empty
        baseTranscriptProjection = .empty
        fullTranscriptProjection = .empty
        workingTranscriptProjection = .empty
        transcriptProjection = .empty
        turnProjectionCaches = [:]
        archivedTranscriptSnapshot = .empty
        isCompressedHistoryRevealed = false
        transcriptProjectionProtection = .none
        transcriptCanonicalVisibleRowCount = 0
        transcriptProjectionCounts = .zero
        transcriptAnalyticsSnapshot = .init()
        transcriptPerformanceSnapshot = .empty
        rawToolResultPayloadRenderRevisionByItemID = [:]
        derivedTranscriptSyncState = nil
    }

    func replaceItems(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .testOverride)
        pendingTurnRuntimeAnchors.removeAll()
        agentMessageRuntimeFootersByItemID.removeAll()
        deferredActiveAgentRunTimerRollback = nil
        pendingSourceItemsMutationSummary = nil
        onSourceItemsChanged?(self, .replaceAll)
        lastActivityAt = Date()
        isDirty = true
    }

    func appendItem(_ item: AgentChatItem) {
        // A message sent into an attempt Claude Code started by itself is what that attempt answers.
        if item.kind == .user, let owner = activeRunOwnership, claudeTerminalAnchor?.ownership == owner {
            claudeTerminalAnchor = (owner, .exact(item.id))
        }
        var newItem = item
        newItem.sequenceIndex = nextSequenceIndex
        nextSequenceIndex += 1
        let candidateItems = items + [newItem]
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "appendItem") {
            if newItem.kind == .user {
                hasSentFirstMessage = true
                lastUserMessageAt = newItem.timestamp
            }
            lastActivityAt = Date()
            isDirty = true
            return
        }
        let appendedIndex = items.count
        suppressSourceItemsChanged = true
        items.append(newItem)
        suppressSourceItemsChanged = false
        reconcileIncrementalEphemeralPayload(previousItem: nil, updatedItem: newItem)
        appendToolCorrelationIndexes(for: newItem, at: appendedIndex)
        finishIncrementalSourceItemsMutation(.append(index: appendedIndex, itemKind: newItem.kind))
        if newItem.kind == .user {
            hasSentFirstMessage = true
            lastUserMessageAt = newItem.timestamp
        }
        lastActivityAt = Date()
        isDirty = true
    }

    func replaceItem(at index: Int, with updatedItem: AgentChatItem) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        guard updatedItem != previousItem else { return }
        var candidateItems = items
        candidateItems[index] = updatedItem
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "replaceItem") {
            lastActivityAt = Date()
            isDirty = true
            return
        }
        suppressSourceItemsChanged = true
        items[index] = updatedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, updatedItem.sequenceIndex + 1)
        reconcileIncrementalEphemeralPayload(previousItem: previousItem, updatedItem: updatedItem)
        updateToolCorrelationIndexes(previousItem: previousItem, updatedItem: updatedItem, at: index)
        finishIncrementalSourceItemsMutation(
            .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind)
        )
        lastActivityAt = Date()
        isDirty = true
    }

    func mutateItem(at index: Int, _ mutate: (inout AgentChatItem) -> Void) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        guard updatedItem != previousItem else { return }
        var candidateItems = items
        candidateItems[index] = updatedItem
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "mutateItem") {
            lastActivityAt = Date()
            isDirty = true
            return
        }
        suppressSourceItemsChanged = true
        items[index] = updatedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, updatedItem.sequenceIndex + 1)
        reconcileIncrementalEphemeralPayload(previousItem: previousItem, updatedItem: updatedItem)
        updateToolCorrelationIndexes(previousItem: previousItem, updatedItem: updatedItem, at: index)
        finishIncrementalSourceItemsMutation(.mutate(index: index, itemKind: updatedItem.kind))
        lastActivityAt = Date()
        isDirty = true
    }

    @discardableResult
    func removeItem(at index: Int) -> AgentChatItem? {
        guard items.indices.contains(index) else { return nil }
        let removed = items[index]
        suppressSourceItemsChanged = true
        items.remove(at: index)
        suppressSourceItemsChanged = false
        reconcileIncrementalEphemeralPayload(previousItem: removed, updatedItem: nil)
        rebuildToolCorrelationIndexes()
        finishIncrementalSourceItemsMutation(.remove(index: index, itemKind: removed.kind))
        lastActivityAt = Date()
        isDirty = true
        return removed
    }

    func updateLastItem(_ mutate: (inout AgentChatItem) -> Void) {
        guard !items.isEmpty else { return }
        let index = items.count - 1
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        guard updatedItem != previousItem else { return }
        var candidateItems = items
        candidateItems[index] = updatedItem
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "updateLastItem") {
            lastActivityAt = Date()
            isDirty = true
            return
        }
        suppressSourceItemsChanged = true
        items[index] = updatedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, updatedItem.sequenceIndex + 1)
        reconcileIncrementalEphemeralPayload(previousItem: previousItem, updatedItem: updatedItem)
        updateToolCorrelationIndexes(previousItem: previousItem, updatedItem: updatedItem, at: index)
        finishIncrementalSourceItemsMutation(
            .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind)
        )
        lastActivityAt = Date()
        isDirty = true
    }

    func bashLiveExecution(for transcriptItemID: UUID) -> AgentModeViewModel.BashLiveExecutionState? {
        guard let key = bashLiveExecutionKeyByTranscriptItemID[transcriptItemID] else { return nil }
        return bashLiveExecutionByKey[key]
    }

    func setBashLiveExecution(_ state: AgentModeViewModel.BashLiveExecutionState) {
        bashLiveExecutionByKey[state.executionKey] = state
        bashLiveExecutionKeyByTranscriptItemID[state.transcriptItemID] = state.executionKey
        lastActivityAt = Date()
    }

    @discardableResult
    func removeBashLiveExecution(forKey key: String) -> AgentModeViewModel.BashLiveExecutionState? {
        guard let removed = bashLiveExecutionByKey.removeValue(forKey: key) else { return nil }
        bashLiveExecutionKeyByTranscriptItemID.removeValue(forKey: removed.transcriptItemID)
        lastActivityAt = Date()
        return removed
    }

    @discardableResult
    func removeBashLiveExecution(forTranscriptItemID transcriptItemID: UUID) -> AgentModeViewModel.BashLiveExecutionState? {
        guard let key = bashLiveExecutionKeyByTranscriptItemID[transcriptItemID] else { return nil }
        return removeBashLiveExecution(forKey: key)
    }

    func clearBashLiveExecutions() {
        guard !bashLiveExecutionByKey.isEmpty || !bashLiveExecutionKeyByTranscriptItemID.isEmpty else { return }
        bashLiveExecutionByKey.removeAll()
        bashLiveExecutionKeyByTranscriptItemID.removeAll()
        lastActivityAt = Date()
    }
}

extension AgentModeViewModel {
    /// Source-compatibility alias for the extracted per-tab session type.
    typealias TabSession = AgentTabSession
}
