import AppKit
import Combine
import RepoPromptDomainRuntime
import SwiftUI

// AgentLogEntry and AgentLogEntryType are defined in Models/Agent/AgentLogModels.swift

enum AgentRunState: Equatable {
    case idle
    case running(UUID)
    case completed
    case cancelled
    case failed(String)

    var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    static func == (lhs: AgentRunState, rhs: AgentRunState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.completed, .completed), (.cancelled, .cancelled):
            true
        case let (.running(a), .running(b)):
            a == b
        case let (.failed(a), .failed(b)):
            a == b
        default:
            false
        }
    }
}

struct AgentRun: Identifiable {
    let id = UUID()
    let timestamp: Date
    let log: [AgentLogEntry]
    let state: AgentRunState
}

// DiscoveryQuestion and UserQuestionResponse are defined in Models/Agent/UserInteractionModels.swift

/// Immutable origin of a generated Context Builder answer
struct ContextBuilderGeneratedAnswerRoute: Equatable {
    let workspaceID: UUID
    let tabID: UUID
    let chatID: String
}

private extension ContextBuilderTabConfig {
    var followUpType: ContextBuilderFollowUpType {
        followUpTypeRaw.flatMap(ContextBuilderFollowUpType.init(rawValue:)) ?? .plan
    }
}

/// Selected follow-up type for discovery auto-generate
enum ContextBuilderFollowUpType: String, CaseIterable, Codable {
    case plan
    case review
    case question

    /// Convert to HeadlessMode for generation
    var headlessMode: HeadlessMode {
        switch self {
        case .plan: .plan
        case .review: .review
        case .question: .chat
        }
    }

    /// Response type string for discovery prompt
    var responseTypeString: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .plan: "Plan"
        case .review: "Review"
        case .question: "Question"
        }
    }

    var icon: String {
        switch self {
        case .plan: "doc.text"
        case .review: "magnifyingglass"
        case .question: "questionmark.circle"
        }
    }

    var description: String {
        switch self {
        case .plan: "Generate an implementation plan"
        case .review: "Review code changes"
        case .question: "Answer a question about the codebase"
        }
    }

    /// Label for the Generate button ("Answer" instead of "Question")
    var buttonLabel: String {
        switch self {
        case .plan: "Plan"
        case .review: "Review"
        case .question: "Answer"
        }
    }
}

/// Where the task running an admitted MCP call leaves its result for the request that awaits
/// it. Both run on the main actor, so the result need not be sendable.
@MainActor
private final class MCPCallOutcome<Reply> {
    var result: Result<Reply, Error>?
}

private enum ContextBuilderMCPRoutingError: LocalizedError {
    case completedWithoutRoute(agentDisplayName: String, clientName: String)
    case routingFailed(agentDisplayName: String, clientName: String)

    var errorDescription: String? {
        switch self {
        case let .completedWithoutRoute(agentDisplayName, clientName):
            "mcp_completed_without_route: \(agentDisplayName) finished before opening the expected MCP client '\(clientName)'. No Context Builder selection was committed."
        case let .routingFailed(agentDisplayName, clientName):
            "mcp_routing_failed: \(agentDisplayName) lost ownership of the expected MCP client '\(clientName)' before routing committed. The run was terminated and MCP bootstrap state was released."
        }
    }
}

@MainActor
final class ContextBuilderAgentViewModel: ObservableObject {
    typealias ProviderFactory = (
        _ agent: AgentProviderKind,
        _ modelString: String?,
        _ workspacePath: String?,
        _ modelParameterSelections: [ACPModelParameterSelection]
    ) -> HeadlessAgentProvider

    /// Whether another window holds a claim or an active run for a workspace's tab.
    typealias TabHeldInAnotherWindowCheck = @MainActor (_ workspaceID: UUID, _ tabID: UUID) -> Bool

    private func debugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            if AgentRuntimeProviderService.enableDebugLogging {
                print("[DiscoverAgent] \(message())")
            }
        #endif
    }

    @MainActor
    final class TabSession: ObservableObject {
        private static let maxLogEntries = 5

        let tabID: UUID
        @Published var agentLog: [AgentLogEntry]
        /// Total tool calls for the current run (tracked separately since agentLog is limited)
        @Published var toolCallCount: Int = 0

        private static let assistantOutputDedupeKey = "assistant-output"

        private var logEntryIDByDedupeKey: [String: UUID] = [:]

        /// Inserts or updates a log entry at the front (newest-first) and trims to keep only the last `maxLogEntries`.
        /// When `dedupeKey` is supplied, subsequent entries with the same key update the existing visible row
        /// without incrementing the tool-call count.
        @discardableResult
        func appendLogEntry(_ entry: AgentLogEntry, dedupeKey: String? = nil) -> Bool {
            if let dedupeKey {
                if let existingID = logEntryIDByDedupeKey[dedupeKey],
                   let index = agentLog.firstIndex(where: { $0.id == existingID })
                {
                    let existingEntry = agentLog[index]
                    guard existingEntry.type != entry.type || existingEntry.message != entry.message else {
                        return false
                    }
                    agentLog[index] = AgentLogEntry(
                        id: existingEntry.id,
                        timestamp: entry.timestamp,
                        type: entry.type,
                        message: entry.message
                    )
                    return true
                }

                logEntryIDByDedupeKey[dedupeKey] = entry.id
            }

            if entry.type == .tool {
                toolCallCount += 1
            }
            agentLog.insert(entry, at: 0)
            trimLogEntriesIfNeeded()
            return true
        }

        /// Applies the bounded preview produced by the active run's linear output accumulator.
        @discardableResult
        func applyAssistantOutputPreview(_ preview: String?) -> Bool {
            guard let preview, !preview.isEmpty else {
                return removeLogEntry(dedupeKey: Self.assistantOutputDedupeKey)
            }
            return appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .assistant, message: preview),
                dedupeKey: Self.assistantOutputDedupeKey
            )
        }

        /// Clears the log and resets run-scoped log state for a new run.
        func resetLog() {
            agentLog = []
            toolCallCount = 0
            logEntryIDByDedupeKey = [:]
            lastAgentOutput = nil
            usedAgentOutputAsPrompt = false
        }

        private func trimLogEntriesIfNeeded() {
            guard agentLog.count > Self.maxLogEntries else { return }
            agentLog.removeLast(agentLog.count - Self.maxLogEntries)
            pruneDedupeKeysForVisibleLog()
        }

        private func pruneDedupeKeysForVisibleLog() {
            let visibleIDs = Set(agentLog.map(\.id))
            logEntryIDByDedupeKey = logEntryIDByDedupeKey.filter { visibleIDs.contains($0.value) }
        }

        private func removeLogEntry(dedupeKey: String) -> Bool {
            guard let existingID = logEntryIDByDedupeKey.removeValue(forKey: dedupeKey),
                  let index = agentLog.firstIndex(where: { $0.id == existingID })
            else {
                return false
            }
            agentLog.remove(at: index)
            return true
        }

        @Published var agentRunState: AgentRunState
        @Published var isAgentBusy: Bool
        @Published var isCancelling: Bool
        /// Latches user cancel intent for the active discover run.
        /// Used to suppress automatic follow-up generation even if the run exits as completed.
        var didUserCancelActiveContextBuilderRun: Bool = false
        @Published var runHistory: [AgentRun]
        /// Immutable origin of the generated answer (wiped on new discovery run)
        @Published var generatedAnswerRoute: ContextBuilderGeneratedAnswerRoute?

        // Per-tab plan UI state
        @Published var isBackgroundPlanGenerating: Bool
        @Published var backgroundPlanError: String?
        @Published var backgroundPlanResponseText: String?
        @Published var backgroundPlanReasoningText: String?
        var backgroundPlanResponsePreviewText: String?
        var backgroundPlanReasoningPreviewText: String?

        /// Claim on the tab's single Context Builder operation: a discovery run plus the follow-up
        /// it owns. Releases match on `id`, so a finished run cannot free a successor's claim.
        struct OperationToken: Equatable {
            enum Origin: Equatable {
                case ui
                case mcp
            }

            let id: UUID
            let origin: Origin
            /// Workspace the operation targets, fixed for as long as the token is held.
            var workspaceID: UUID?
            /// True once a UI run's discovery has cleared its routing policy and only its
            /// follow-up still holds the tab. A new UI run may then supersede that follow-up.
            var isHeldByFollowUpOnly = false
            let claimedAt = Date()
            /// When the answer's chat came to exist, which hands the tab's activity over to the Oracle.
            var answerStartedAt: Date?
            /// A failure that ends the MCP call in a reply instead of an error. `performAdmittedMCPCall` records it
            /// once the call has returned, because a call cancelled after the failure ends as cancelled.
            var replyFailure: String?

            /// Whether a new UI run may take the tab while this token is held.
            var admitsNewUIRun: Bool {
                origin == .ui && isHeldByFollowUpOnly
            }
        }

        var operationToken: OperationToken?
        var isMCPControlledRun: Bool {
            operationToken?.origin == .mcp
        }

        /// Cancels the MCP call that holds the tab, for as long as the call holds it: before its run
        /// is registered there is no run to cancel, and after that run has ended the call can still
        /// be working on the tab. `tokenID` names the claim that installed it, so it never acts for
        /// a later holder.
        struct PreparationCancellation {
            let tokenID: UUID
            let cancel: @MainActor () -> Void
        }

        var preparationCancellation: PreparationCancellation?

        /// Only a missing roster allows a fresh lookup, even when discovery captured no primary.
        var mcpRoster: ContextBuilderOracleRoster?

        func captureMCPFollowUp(_ configuration: ContextBuilderMCPRunConfiguration, planModelName: String?) {
            mcpRoster = configuration.oracleRoster
            mcpResponseType = configuration.responseType
            mcpPlanModel = planModelName
        }

        /// MCP response_type requested (plan/question/review/clarify) - only set during MCP runs
        var mcpResponseType: String?

        /// Model name that will be used for MCP plan generation (resolved at run start)
        var mcpPlanModel: String?

        /// True if agent output was copied to prompt area (set during completion)
        var usedAgentOutputAsPrompt: Bool = false

        /// Last extracted agent output (set during completion for MCP snapshot)
        var lastAgentOutput: String?

        // MARK: - Run-Start Captured State (prevents tab bleed)

        /// Prompt text captured when discovery run started
        var runStartPromptText: String?
        /// File selection captured when discovery run started
        var runStartSelection: StoredSelection?
        /// Selected Context Builder prompt IDs captured when run started
        var runStartContextBuilderPromptIDs: Set<UUID>?
        /// The instructions of the call that started the run, or else the tab's
        var runStartInstructions: String?
        /// Origin-resolved behavior captured with the prompt and selection
        var runStartBehavior: ContextBuilderRunBehavior?
        /// Agent/model used for the most recent run (kept for log display + cleanup)
        var lastRunAgentKind: AgentProviderKind?
        var lastRunModelRaw: String?

        // MARK: - Clarifying Questions State

        /// Pending structured ask_user interaction from the agent awaiting user response
        @Published var pendingAskUser: AgentAskUserPendingState?
        /// Continuation to resume after user responds (internal, not published)
        var askUserContinuation: CheckedContinuation<AgentAskUserResponse, Error>?
        /// Run that owns the pending interaction and all timeout/response callbacks.
        var pendingAskUserRunID: UUID?
        /// Task for question timeout handling
        var askUserTimeoutTask: Task<Void, Never>?
        /// Generation token for timeout reset/cancellation races
        var pendingAskUserTimeoutGeneration: UInt64 = 0

        private(set) var runLifecycleTracker = AgentRunLifecycleTracker()
        var activeRunOwnership: AgentRunOwnership? {
            runLifecycleTracker.activeOwnership
        }

        var activeRunAttemptID: UUID? {
            activeRunOwnership?.attemptID
        }

        var activeRunLiveness: AgentRunLivenessSnapshot? {
            runLifecycleTracker.liveness
        }

        var boundClientID: String?

        // MARK: - Background Plan Generation (per-tab tracking)

        /// Task handle for this tab's background plan generation
        var backgroundPlanTask: Task<Void, Never>?

        /// The newest follow-up launched for this tab whose task has not finished. Cancelling a
        /// follow-up only requests its end, so it stays current until its task has unwound; a
        /// newer launch replaces it at once.
        var currentFollowUpID: UUID?

        /// Whether `followUpID` may still write this tab's follow-up state. A replaced follow-up
        /// may not: that state belongs to its successor. MCP follow-ups pass no identity; the
        /// MCP operation token they run under is what scopes them.
        func ownsFollowUpState(_ followUpID: UUID?) -> Bool {
            followUpID == nil || currentFollowUpID == followUpID
        }

        /// A finished chat can already be answering a later question when its siblings stop.
        var followUpQueries: [UUID: UUID] = [:]

        @discardableResult
        func beginRunAttempt(source: String) -> AgentRunOwnership {
            let ownership = runLifecycleTracker.begin(tabID: tabID, persistentSessionID: nil)
            #if DEBUG
                AgentModePerfDiagnostics.increment("contextBuilder.run.lifecycle.attempt.started")
                AgentModePerfDiagnostics.increment("contextBuilder.run.lifecycle.attempt.started.source.\(source)")
            #endif
            return ownership
        }

        @discardableResult
        func recordRunProgress(
            ownership: AgentRunOwnership,
            kind: AgentRunLivenessSignalKind,
            stage: AgentRunLifecycleStage,
            retryIntent: AgentRunRetryIntent = .none,
            timestampUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) -> AgentRunProgressAcceptance {
            let result = runLifecycleTracker.record(
                ownership: ownership,
                kind: kind,
                stage: stage,
                retryIntent: retryIntent,
                timestampUptimeNanoseconds: timestampUptimeNanoseconds
            )
            #if DEBUG
                if case let .rejected(reason) = result {
                    AgentModePerfDiagnostics.increment("contextBuilder.run.lifecycle.progress.rejected.\(reason.rawValue)", tabID: tabID)
                }
            #endif
            return result
        }

        @discardableResult
        func endRunAttempt(ifCurrent ownership: AgentRunOwnership, source: String) -> Bool {
            guard runLifecycleTracker.end(ifCurrent: ownership) else { return false }
            recordRunAttemptEnded(source: source)
            return true
        }

        @discardableResult
        func endCurrentRunAttempt(source: String) -> Bool {
            guard let ownership = activeRunOwnership, runLifecycleTracker.end(ifCurrent: ownership) else { return false }
            recordRunAttemptEnded(source: source)
            return true
        }

        private func recordRunAttemptEnded(source: String) {
            #if DEBUG
                AgentModePerfDiagnostics.increment("contextBuilder.run.lifecycle.attempt.ended")
                AgentModePerfDiagnostics.increment("contextBuilder.run.lifecycle.attempt.ended.source.\(source)")
            #endif
        }

        init(tabID: UUID) {
            self.tabID = tabID
            agentLog = []
            agentRunState = .idle
            isAgentBusy = false
            isCancelling = false
            didUserCancelActiveContextBuilderRun = false
            runHistory = []
            generatedAnswerRoute = nil
            isBackgroundPlanGenerating = false
            backgroundPlanError = nil
            backgroundPlanResponseText = nil
            backgroundPlanReasoningText = nil
            backgroundPlanResponsePreviewText = nil
            backgroundPlanReasoningPreviewText = nil
            operationToken = nil
            mcpRoster = nil
            followUpQueries.removeAll()
            pendingAskUser = nil
            askUserContinuation = nil
            pendingAskUserRunID = nil
            askUserTimeoutTask = nil
            pendingAskUserTimeoutGeneration = 0
        }
    }

    // MARK: - MCP Programmatic Run Support

    /// Immutable terminal handoff for an MCP-controlled Context Builder run.
    struct MCPContextBuilderRunCompletion {
        let runID: UUID
        let tabID: UUID
        let identity: WorkspaceSelectionIdentity?
        let agentKind: AgentProviderKind?
        let modelRaw: String?
        let terminalDisposition: ContextBuilderRunTerminalOutcome
        /// Combined assistant output text from the agent run.
        let agentOutput: String?
        /// True if agent output was copied to the prompt area (prompt was empty).
        let usedAgentOutputAsPrompt: Bool
        /// Exact workspace/tab value captured by the terminal commit before child cleanup.
        let committedTab: MCPServerViewModel.ContextBuilderCommittedTabSnapshot?

        var runState: AgentRunState {
            terminalDisposition.runState
        }
    }

    /// Owns active and terminal-cleanup Context Builder attempts.
    private let runRegistry = ContextBuilderRunRegistry()

    private enum OperationClaimResult {
        case claimed
        case windowClosing
        /// The tab is closing, or its workspace no longer holds it.
        case tabUnavailable
        case tabBusy
        /// Another window holds the tab. Nothing in this window's own state shows it, which is why
        /// the Run entry reports this refusal.
        case tabBusyInAnotherWindow
    }

    /// Tabs whose close is still retiring their work, counted because a stashed tab can be
    /// restored and closed again before its first close has finished.
    private var closingTabCounts: [UUID: Int] = [:]

    private static let tabBusyMessage = "Context Builder is already running for this tab."

    private static var tabBusyError: NSError {
        NSError(
            domain: "DiscoverAgent",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: tabBusyMessage]
        )
    }

    private static let missingProviderRootMessage =
        "The target workspace has no usable provider root. Open or repair that workspace before running Context Builder."

    /// Admits at most one Context Builder operation per tab. The check and the claim share one
    /// main-actor turn, so two entry paths cannot both pass the check.
    ///
    /// A refused claim leaves the set of sessions unchanged: a session is created only when the
    /// claim is admitted. The tab's availability is checked here because a caller can suspend
    /// between checking that the tab exists and claiming it. A tab whose close is still in
    /// progress stays unavailable.
    private func claimOperationToken(
        _ id: UUID,
        origin: TabSession.OperationToken.Origin,
        forTabID tabID: UUID,
        workspaceID: UUID?
    ) -> OperationClaimResult {
        guard !hasPreparedForWindowClose else { return .windowClosing }
        guard closingTabCounts[tabID] == nil,
              let workspaceID,
              workspaceManager?.composeTab(
                  for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
              ) != nil
        else { return .tabUnavailable }
        let existing = sessions[tabID]
        guard runRegistry.activeRecord(tabID: tabID) == nil,
              existing?.agentRunState.isRunning != true,
              existing?.isAgentBusy != true
        else { return .tabBusy }

        if let held = existing?.operationToken {
            // A UI run restarts over its own tab's follow-up; every other holder keeps the tab.
            guard origin == .ui, held.admitsNewUIRun else { return .tabBusy }
        } else if origin == .mcp, existing?.isBackgroundPlanGenerating == true || existing?.currentFollowUpID != nil {
            return .tabBusy
        }

        // Windows that show one workspace have separate sessions for the same stored tabs.
        guard isTabHeldInAnotherWindow?(workspaceID, tabID) != true else { return .tabBusyInAnotherWindow }

        let session = session(for: tabID)
        session.operationToken = TabSession.OperationToken(id: id, origin: origin, workspaceID: workspaceID)
        publishOperationTokenHold(forTabID: tabID)
        return .claimed
    }

    /// Whether this window holds a claim or an active run for `tabID` of `workspaceID`. A UI claim
    /// that only a follow-up still holds counts, because only its own window may take it over.
    /// The workspace compared is the one the claim or the run was admitted for, which can differ
    /// from the one the window shows. Other windows ask this while the window manager tracks this
    /// window: while it is open, and afterwards through a closing-window reference that still
    /// resolves.
    func holdsOperation(onTab tabID: UUID, inWorkspace workspaceID: UUID) -> Bool {
        if sessions[tabID]?.operationToken?.workspaceID == workspaceID {
            return true
        }
        guard let record = runRegistry.activeRecord(tabID: tabID) else { return false }
        // A UI run records no workspace of its own; the claim it runs under does.
        let recordWorkspaceID = record.mcpConfiguration?.identity.workspaceID
            ?? record.session.operationToken?.workspaceID
        return recordWorkspaceID == workspaceID
    }

    @discardableResult
    private func releaseOperationToken(_ id: UUID, from session: TabSession?) -> Bool {
        guard let session, session.operationToken?.id == id else { return false }
        session.operationToken = nil
        removePreparationCancellation(installedBy: id, from: session)
        publishOperationTokenHold(forTabID: session.tabID)
        return true
    }

    private func removePreparationCancellation(installedBy tokenID: UUID, from session: TabSession) {
        guard session.preparationCancellation?.tokenID == tokenID else { return }
        session.preparationCancellation = nil
    }

    /// Called once a UI run's routing policy is cleared. The token outlives discovery only while
    /// the tab has a follow-up whose task has not finished, cancelled or not; that follow-up's
    /// settlement releases it.
    private func settleUIOperationToken(for record: ContextBuilderRunRecord) {
        // The claim is on the run's own session unless a workspace switch moved it to the
        // session that took its place.
        let session = sessions[record.tabID].flatMap { $0.operationToken?.id == record.runID ? $0 : nil }
            ?? record.session
        guard session.operationToken?.id == record.runID else { return }
        if session.currentFollowUpID != nil {
            session.operationToken?.isHeldByFollowUpOnly = true
            publishOperationTokenHold(forTabID: session.tabID)
        } else {
            releaseOperationToken(record.runID, from: session)
        }
    }

    /// Called when the tab's current follow-up settles. One that settles before its run's routing
    /// policy is cleared leaves the release to `settleUIOperationToken(for:)`.
    private func releaseUIOperationTokenAfterFollowUp(from session: TabSession) {
        guard let held = session.operationToken, held.isHeldByFollowUpOnly else { return }
        releaseOperationToken(held.id, from: session)
    }

    /// Keeps `tabsHeldAgainstNewRun` in step with the tab's operation token. It reads the tab's
    /// live session, so a release that reaches a session the tab no longer uses cannot hide the
    /// claim its replacement holds.
    private func publishOperationTokenHold(forTabID tabID: UUID) {
        publishActivity(forTabID: tabID)
        let isHeld = sessions[tabID]?.operationToken.map { !$0.admitsNewUIRun } ?? false
        guard tabsHeldAgainstNewRun.contains(tabID) != isHeld else { return }
        if isHeld {
            tabsHeldAgainstNewRun.insert(tabID)
        } else {
            tabsHeldAgainstNewRun.remove(tabID)
        }
    }

    /// Copies the claim of the tab's live session, or its absence, to the window's tab activity.
    private func publishActivity(forTabID tabID: UUID) {
        let token = sessions[tabID]?.operationToken
        workspaceManager?.tabActivity.setBuilder(
            token.map {
                TabActivity.Builder(
                    claimID: $0.id, startedAt: $0.claimedAt, answerStartedAt: $0.answerStartedAt, canStop: $0.origin == .mcp
                )
            },
            workspaceID: token?.workspaceID,
            tabID: tabID
        )
    }

    /// The answer's chat exists, so the tab's activity is the Oracle's from here on, and an earlier Oracle failure in
    /// the tab gives way to this run.
    private func noteAnswerStarted(in session: TabSession) {
        guard session.operationToken != nil, session.operationToken?.answerStartedAt == nil else { return }
        session.operationToken?.answerStartedAt = Date()
        publishActivity(forTabID: session.tabID)
    }

    /// Records the failure of the MCP call that holds `tabID` with `controlToken`, and nothing for any other call.
    /// Before the handover it is Context Builder's failure. After it, it is the Oracle's, unless the Oracle has already
    /// recorded one for this answer.
    func noteCallFailure(forTabID tabID: UUID, controlToken: UUID?, message: String) {
        guard let session = sessions[tabID], let token = session.operationToken, token.id == controlToken,
              token.origin == .mcp, let workspaceID = token.workspaceID, let manager = workspaceManager
        else { return }
        let key = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        guard token.answerStartedAt != nil else {
            manager.recordTabActivityFailure(.builder, in: key, id: token.id, message: message, chatID: nil)
            return
        }
        // The Oracle records its own failure of the answer's chat first. That chat is made at the handover, so a failure
        // with its ID belongs to this call.
        if let answerChatID = session.generatedAnswerRoute?.chatID,
           manager.tabActivity.activity(for: key)?.oracleFailure?.chatID == answerChatID
        {
            return
        }
        manager.recordTabActivityFailure(
            .oracle, in: key, id: token.id, message: message, chatID: session.generatedAnswerRoute?.chatID
        )
    }

    /// Keeps `message` as the `replyFailure` of the MCP call that holds `tabID` with `controlToken`, and does nothing
    /// for any other call.
    func noteReplyFailure(forTabID tabID: UUID, controlToken: UUID?, message: String) {
        guard let controlToken, let token = sessions[tabID]?.operationToken, token.id == controlToken,
              token.origin == .mcp
        else { return }
        sessions[tabID]?.operationToken?.replyFailure = message
    }

    private func workspace(owning tabID: UUID) -> WorkspaceModel? {
        workspaceManager?.workspaces.first { workspace in
            workspace.composeTabs.contains { $0.id == tabID }
        }
    }

    #if DEBUG
        struct RunTestHooks {
            typealias MCPFollowUpModelSelection = (
                model: AIModel,
                chatPresetID: UUID?,
                mcpControlInfo: String?
            )
            typealias MCPFollowUpRunner = @MainActor @Sendable (
                _ mode: HeadlessMode,
                _ prompt: String,
                _ selection: StoredSelection
            ) async throws -> ChatSendReply
            typealias UIFollowUpRunner = @MainActor @Sendable (
                _ tabID: UUID,
                _ mode: HeadlessMode
            ) async throws -> ChatSendReply

            let beforeProcessingProviderEvent: ((_ result: AIStreamResult, _ runID: UUID) async -> Void)?
            let providerEventDisposition: ((_ result: AIStreamResult, _ runID: UUID, _ accepted: Bool) -> Void)?
            let teardownCompleted: ((_ runID: UUID) -> Void)?
            let allowSyntheticRoutingWithoutFinalContext: Bool
            let resolveMCPFollowUpModel: ((_ mode: String) async throws -> MCPFollowUpModelSelection)?
            let runMCPFollowUp: MCPFollowUpRunner?
            /// Stands in for the Oracle generation of a UI follow-up, so a test can hold one in flight.
            let runUIFollowUp: UIFollowUpRunner?
            let validateContextBuilderProviders: (@MainActor @Sendable () async -> Void)?
            /// Captures the exact committed tab snapshot at the commit seam so tests can assert the
            /// authoritative provider provenance instead of the racy live compose-tab UI projection.
            let committedTabSnapshotCaptured: (
                (_ runID: UUID, _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot) -> Void
            )?
            let afterCommittedTabSnapshotCaptured: (@MainActor @Sendable (
                _ runID: UUID,
                _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot
            ) async -> Void)?

            init(
                beforeProcessingProviderEvent: ((_ result: AIStreamResult, _ runID: UUID) async -> Void)?,
                providerEventDisposition: ((_ result: AIStreamResult, _ runID: UUID, _ accepted: Bool) -> Void)?,
                teardownCompleted: ((_ runID: UUID) -> Void)?,
                allowSyntheticRoutingWithoutFinalContext: Bool = false,
                resolveMCPFollowUpModel: ((_ mode: String) async throws -> MCPFollowUpModelSelection)? = nil,
                runMCPFollowUp: MCPFollowUpRunner? = nil,
                runUIFollowUp: UIFollowUpRunner? = nil,
                validateContextBuilderProviders: (@MainActor @Sendable () async -> Void)? = nil,
                committedTabSnapshotCaptured: (
                    (_ runID: UUID, _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot) -> Void
                )? = nil,
                afterCommittedTabSnapshotCaptured: (@MainActor @Sendable (
                    _ runID: UUID,
                    _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot
                ) async -> Void)? = nil
            ) {
                self.beforeProcessingProviderEvent = beforeProcessingProviderEvent
                self.providerEventDisposition = providerEventDisposition
                self.teardownCompleted = teardownCompleted
                self.allowSyntheticRoutingWithoutFinalContext = allowSyntheticRoutingWithoutFinalContext
                self.resolveMCPFollowUpModel = resolveMCPFollowUpModel
                self.runMCPFollowUp = runMCPFollowUp
                self.runUIFollowUp = runUIFollowUp
                self.validateContextBuilderProviders = validateContextBuilderProviders
                self.committedTabSnapshotCaptured = committedTabSnapshotCaptured
                self.afterCommittedTabSnapshotCaptured = afterCommittedTabSnapshotCaptured
            }
        }

        private var runTestHooks: RunTestHooks?

        func installRunTestHooks(_ hooks: RunTestHooks?) {
            runTestHooks = hooks
        }

        func activeRunIDForTesting(tabID: UUID) -> UUID? {
            runRegistry.activeRecord(tabID: tabID)?.runID
        }

        func isRunTeardownPendingForTesting(runID: UUID) -> Bool {
            runRegistry.record(runID: runID)?.isTeardownPending == true
        }

        func replaceSessionForTesting(tabID: UUID) {
            sessions[tabID] = TabSession(tabID: tabID)
            publishActivity(forTabID: tabID)
        }

        /// Stands in for the moment an answer's chat exists, which needs a real Oracle otherwise.
        func noteAnswerStartedForTesting(tabID: UUID, chatID: String) {
            guard let session = sessions[tabID], let workspaceID = session.operationToken?.workspaceID else { return }
            session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(workspaceID: workspaceID, tabID: tabID, chatID: chatID)
            noteAnswerStarted(in: session)
        }

        func retireStaleRunRecordForTesting(
            _ record: ContextBuilderRunRecord,
            waiterResolution: ContextBuilderRunWaiterResolution = .snapshot,
            cancelExecution: Bool = true
        ) {
            retireContextBuilderRunRecordWithoutPublishing(
                record,
                waiterResolution: waiterResolution,
                cancelExecution: cancelExecution,
                source: "contextBuilder.testing.staleRetirement"
            )
        }

        @discardableResult
        func registerRunRecordForTesting(
            _ record: ContextBuilderRunRecord,
            makeCurrent: Bool,
            releaseActiveSlot: Bool = false
        ) -> Bool {
            if makeCurrent {
                sessions[record.tabID] = record.session
                publishActivity(forTabID: record.tabID)
            }
            guard runRegistry.register(record) else { return false }
            if releaseActiveSlot {
                runRegistry.releaseActiveSlot(for: record)
            }
            return true
        }

        func cancelRunForTesting(
            _ record: ContextBuilderRunRecord,
            waiterResolution: ContextBuilderRunWaiterResolution = .snapshot
        ) {
            cancelRun(record, waiterResolution: waiterResolution, saveHistory: false)
        }

        @discardableResult
        func finalizeRunForTesting(
            _ record: ContextBuilderRunRecord,
            outcome: ContextBuilderRunTerminalOutcome,
            cancelExecution: Bool = false
        ) -> Bool {
            finalizeContextBuilderRun(
                record,
                outcome: outcome,
                waiterResolution: .snapshot,
                cancelExecution: cancelExecution,
                saveHistory: false,
                source: "contextBuilder.testing.finalize"
            )
        }

        @discardableResult
        func finishDeferredCancellationAtSafeBoundaryForTesting(
            _ record: ContextBuilderRunRecord
        ) -> Bool {
            guard let policy = record.consumeDeferredCancellationAtSafeBoundary() else { return false }
            return finalizeContextBuilderRun(
                record,
                outcome: .cancelled,
                waiterResolution: policy.waiterResolution,
                cancelExecution: false,
                saveHistory: policy.saveHistory,
                source: "contextBuilder.testing.safeBoundary"
            )
        }

        func scheduleRunTeardownForTesting(
            _ record: ContextBuilderRunRecord,
            cancelExecution: Bool = true
        ) {
            scheduleRunTeardown(record, cancelExecution: cancelExecution)
        }

        func setCloseSettlementGraceForTesting(_ nanoseconds: UInt64) {
            closeSettlementGraceNanoseconds = nanoseconds
        }

        func acceptsRunEventsForTesting(_ record: ContextBuilderRunRecord) -> Bool {
            acceptsEvents(from: record)
        }

        func retainsRunRecordForTesting(_ record: ContextBuilderRunRecord) -> Bool {
            runRegistry.record(runID: record.runID) === record
        }
    #endif

    // MARK: - Published session-scoped proxies

    @Published var agentLog: [AgentLogEntry] = []
    @Published var agentRunState: AgentRunState = .idle
    @Published private(set) var isAgentBusy: Bool = false
    @Published private(set) var isCancelling: Bool = false
    @Published var runHistory: [AgentRun] = []
    @Published private(set) var toolCallCount: Int = 0
    @Published private(set) var runAgentKind: AgentProviderKind?
    @Published private(set) var runModelRaw: String?
    @Published private(set) var codexDynamicModels: [CodexAppServerClient.RemoteModel] = []
    @Published private(set) var acpDynamicModelRevision: Int = 0
    @Published private(set) var availableAgents: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none)
    @Published var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue, !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModelRaw) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
            }
            updateDynamicModelPolling()
            persistAgentModelToEffectiveProfile()
        }
    }

    @Published var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            guard selectedModelRaw != oldValue, !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModelRaw) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
                return
            }
            let resolvedKnownModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
            if selectedModel != resolvedKnownModel {
                isRestoringState = true
                selectedModel = resolvedKnownModel
                isRestoringState = false
            }
            persistAgentModelToEffectiveProfile()
        }
    }

    @Published var selectedModel: AgentModel = .defaultModel {
        didSet {
            guard selectedModel != oldValue, !isRestoringState else { return }
            if !isModelRawValidForSelectedAgent(selectedModel.rawValue), selectedAgent != .codexExec {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
                isRestoringState = false
                return
            }
            let raw = selectedModel.rawValue
            if selectedModelRaw != raw {
                isRestoringState = true
                selectedModelRaw = raw
                isRestoringState = false
            } else {
                persistAgentModelToEffectiveProfile()
            }
        }
    }

    @Published var contextBuilderInstructions: String = "" {
        didSet {
            guard contextBuilderInstructions != oldValue, !isRestoringState, let shownTab else { return }
            promptManager.typeInstructions(contextBuilderInstructions, in: shownTab)
            promptManager.storeTypedInstructions()
        }
    }

    /// Selected context builder prompt IDs for the current tab
    @Published var selectedContextBuilderPromptIDs: Set<UUID> = [] {
        didSet {
            guard selectedContextBuilderPromptIDs != oldValue else { return }
            store(Array(selectedContextBuilderPromptIDs), in: \.selectedContextBuilderPromptIDs)
        }
    }

    var contextTokenBudget: Int {
        get { settingsManager.contextBuilderBehaviorSettings().contextTokenBudget }
        set { updateContextBuilderBehavior { $0.contextTokenBudget = newValue } }
    }

    var analysisTokenBudget: Int {
        get { settingsManager.contextBuilderBehaviorSettings().analysisTokenBudget }
        set { updateContextBuilderBehavior { $0.analysisTokenBudget = newValue } }
    }

    var enhancementMode: PromptEnhancementMode {
        get { settingsManager.contextBuilderBehaviorSettings().enhancementMode }
        set { updateContextBuilderBehavior { $0.enhancementMode = newValue } }
    }

    var followUpAnalysisEnabled: Bool {
        get { settingsManager.contextBuilderBehaviorSettings().followUpAnalysisEnabled }
        set { updateContextBuilderBehavior { $0.followUpAnalysisEnabled = newValue } }
    }

    /// Selected follow-up type for automatic analysis (plan/review/question)
    @Published var selectedFollowUpType: ContextBuilderFollowUpType = .plan {
        didSet {
            guard selectedFollowUpType != oldValue else { return }
            store(selectedFollowUpType.rawValue, in: \.followUpTypeRaw)
        }
    }

    var allowUIClarifyingQuestions: Bool {
        get { settingsManager.contextBuilderBehaviorSettings().allowUIClarifyingQuestions }
        set {
            updateContextBuilderBehavior { settings in
                settings.allowUIClarifyingQuestions = newValue
                if !newValue {
                    settings.allowMCPClarifyingQuestions = false
                }
            }
        }
    }

    var allowMCPClarifyingQuestions: Bool {
        get { settingsManager.contextBuilderBehaviorSettings().allowMCPClarifyingQuestions }
        set { updateContextBuilderBehavior { $0.allowMCPClarifyingQuestions = newValue } }
    }

    var questionTimeoutSeconds: TimeInterval {
        get { settingsManager.contextBuilderBehaviorSettings().questionTimeoutSeconds }
        set { updateContextBuilderBehavior { $0.questionTimeoutSeconds = newValue } }
    }

    func resetContextBuilderBehaviorSettings() {
        settingsManager.setContextBuilderBehaviorSettings(ContextBuilderDefaults.behaviorSettings, commit: true)
    }

    private func updateContextBuilderBehavior(
        _ mutation: (inout ContextBuilderBehaviorSettings) -> Void
    ) {
        var settings = settingsManager.contextBuilderBehaviorSettings()
        mutation(&settings)
        settingsManager.setContextBuilderBehaviorSettings(settings, commit: true)
    }

    @Published private(set) var sessions: [UUID: TabSession] = [:]

    /// Current tab ID - derived from promptManager (single source of truth)
    var currentTabID: UUID? {
        promptManager.activeComposeTabID
    }

    /// The tab that the shown settings belong to. During a tab change it's a moment ahead of `currentTabID`.
    private(set) var shownTab: WorkspaceSelectionIdentity?
    /// Immutable generated-answer origin synced from the active tab session
    @Published private(set) var generatedAnswerRoute: ContextBuilderGeneratedAnswerRoute?

    // MARK: - Background Plan Generation State

    /// Note: backgroundPlanTask is tracked per-tab in TabSession to allow concurrent plan generation across different tabs.
    /// The single global oracleViewModel is used for all tabs.
    /// True when a plan is being generated in the background (headless mode) - synced from active TabSession
    @Published private(set) var isBackgroundPlanGenerating: Bool = false
    /// Error message if background plan generation failed - synced from active TabSession
    @Published private(set) var backgroundPlanError: String?
    /// Preview-safe projection of the plan response, trimmed to avoid large SwiftUI renders
    @Published private(set) var backgroundPlanResponsePreviewText: String?
    /// Preview-safe projection of the reasoning text, trimmed to avoid large SwiftUI renders
    @Published private(set) var backgroundPlanReasoningPreviewText: String?

    // MARK: - MCP Control State

    /// When true, MCP is controlling the current run and UI auto-generate should be suppressed
    @Published private(set) var isMCPControlledRun: Bool = false
    /// MCP response_type requested (plan/question/review/clarify) - synced from active TabSession
    @Published private(set) var mcpResponseType: String?
    /// Model name that will be used for MCP plan generation - synced from active TabSession
    @Published private(set) var mcpPlanModel: String?

    // MARK: - Clarifying Questions State

    /// Pending structured ask_user interaction from the agent awaiting user response (synced from active TabSession)
    @Published private(set) var pendingAskUser: AgentAskUserPendingState?

    /// Set of tab IDs that currently have an active discovery run (UI or MCP-initiated)
    @Published private(set) var tabsWithActiveContextBuilderRun: Set<UUID> = []

    /// Tabs where the Run control cannot start a run because an operation token still holds the
    /// tab: every held token except a UI token that only a follow-up still holds. A run that was
    /// cancelled or has finished stays here until it has cleared its routing policy and released
    /// the tab, which can be well after it left `tabsWithActiveContextBuilderRun`.
    @Published private(set) var tabsHeldAgainstNewRun: Set<UUID> = []

    private static let backgroundPlanUIRefreshDelayNanos: UInt64 = 200_000_000
    private var pendingBackgroundPlanRefreshTabIDs: Set<UUID> = []
    private var backgroundPlanUIRefreshTask: Task<Void, Never>?

    /// Set of tab IDs that currently have an active plan generation running
    var tabsWithActivePlanGeneration: Set<UUID> {
        Set(sessions.filter(\.value.isBackgroundPlanGenerating).map(\.key))
    }

    // MARK: - Computed properties

    private var activeSession: TabSession? {
        guard let id = currentTabID else { return nil }
        return sessions[id]
    }

    private static let planPreviewCharacterLimit = 64000
    private static let planPreviewLineLimit = 1200

    private static func makePlanPreview(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }

        var preview = text
        var truncated = false

        if preview.count > planPreviewCharacterLimit {
            preview = String(preview.suffix(planPreviewCharacterLimit))
            truncated = true
        }

        let lines = preview.split(whereSeparator: \.isNewline)
        if lines.count > planPreviewLineLimit {
            preview = lines.suffix(planPreviewLineLimit).joined(separator: "\n")
            truncated = true
        }

        if truncated {
            preview = "[Truncated]\n" + preview.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return preview
    }

    private func applyPlanPreview(to session: TabSession) {
        session.backgroundPlanResponsePreviewText = Self.makePlanPreview(from: session.backgroundPlanResponseText)
        session.backgroundPlanReasoningPreviewText = Self.makePlanPreview(from: session.backgroundPlanReasoningText)
    }

    private func applyBackgroundPlanBindings(from session: TabSession) {
        isBackgroundPlanGenerating = session.isBackgroundPlanGenerating
        backgroundPlanError = session.backgroundPlanError
        backgroundPlanResponsePreviewText = session.backgroundPlanResponsePreviewText
        backgroundPlanReasoningPreviewText = session.backgroundPlanReasoningPreviewText
    }

    private func requestBackgroundPlanUIRefresh(
        for tabID: UUID,
        urgent: Bool = false
    ) {
        pendingBackgroundPlanRefreshTabIDs.insert(tabID)
        if urgent {
            flushPendingBackgroundPlanUIRefresh(cancelScheduled: true)
            return
        }
        guard backgroundPlanUIRefreshTask == nil else { return }
        backgroundPlanUIRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.backgroundPlanUIRefreshDelayNanos)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.flushPendingBackgroundPlanUIRefresh()
            }
        }
    }

    private func flushPendingBackgroundPlanUIRefresh(cancelScheduled: Bool = false) {
        if cancelScheduled {
            backgroundPlanUIRefreshTask?.cancel()
        }
        backgroundPlanUIRefreshTask = nil
        guard !pendingBackgroundPlanRefreshTabIDs.isEmpty else { return }
        let tabIDs = pendingBackgroundPlanRefreshTabIDs
        pendingBackgroundPlanRefreshTabIDs.removeAll()
        guard let currentTabID,
              tabIDs.contains(currentTabID),
              let session = sessions[currentTabID],
              isMirroredByWindow(session)
        else { return }
        applyBackgroundPlanBindings(from: session)
    }

    private func clearPendingBackgroundPlanUIRefresh(for tabID: UUID) {
        pendingBackgroundPlanRefreshTabIDs.remove(tabID)
        guard pendingBackgroundPlanRefreshTabIDs.isEmpty else { return }
        backgroundPlanUIRefreshTask?.cancel()
        backgroundPlanUIRefreshTask = nil
    }

    /// Why the chosen agent and model can't run, for the text below them.
    var selectionProblem: String? {
        promptManager.apiSettingsViewModel?.shownContextBuilderProblem(
            in: settingsManager.effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
        )
    }

    /// The agent and model in the header. With nothing chosen and no agent ready, a run still has to find
    /// its agent, so no agent is named.
    var selectionTitle: String {
        guard resolvedPersistedContextBuilderSelection() != nil else { return "Automatic" }
        return "\(selectedAgent.displayName) · \(selectedModelDisplayName)"
    }

    /// The same for the tab's last run.
    var runTitle: String {
        guard let runAgentKind else { return selectionTitle }
        return "\(runAgentKind.displayName) · \(runModelDisplayName)"
    }

    var selectedModelDisplayName: String {
        AgentModelCatalog.displayName(
            for: selectedModelRaw,
            agentKind: selectedAgent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    var runModelDisplayName: String {
        let rawModel = runModelRaw ?? selectedModelRaw
        let agent = runAgentKind ?? selectedAgent
        return AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func modelOptions(for agentKind: AgentProviderKind) -> [AgentModelOption] {
        AgentModelCatalog.savedDefaultOptions(
            for: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    /// Saves a click in the model menu as the user's choice, also on the row that is already shown.
    ///
    /// The model list can change while the menu is open. Setting the agent and the model one after the
    /// other would check the clicked model against the new list and could save a default instead.
    func selectModel(_ rawModel: String, of agent: AgentProviderKind) {
        let changesAgent = agent != selectedAgent
        isRestoringState = true
        selectedAgent = agent
        selectedModelRaw = rawModel
        selectedModel = AgentModel.resolvedModel(forRaw: rawModel, agentKind: agent) ?? .defaultModel
        isRestoringState = false
        AgentModelCatalog.updateLastUsedEffortIfEncoded(agentKind: agent, rawModel: rawModel)
        if changesAgent {
            updateDynamicModelPolling()
        }
        persistAgentModelToEffectiveProfile()
    }

    // MARK: - Dependencies

    private let promptManager: PromptViewModel
    private weak var workspaceManager: WorkspaceManagerViewModel?
    private let mcpServer: MCPServerViewModel
    private let providerFactory: ProviderFactory
    /// `nil` when nothing injected a check: no other window is asked.
    private let isTabHeldInAnotherWindow: TabHeldInAnotherWindowCheck?

    /// Chat VM used for headless plan generation from discovery.
    /// Weak to avoid accidental strong cycles with the view layer.
    private weak var oracleViewModel: OracleViewModel?
    private let maxHistoryCount = 5
    private var isRestoringState = false
    private let settingsManager: GlobalSettingsStore
    private var cancellables = Set<AnyCancellable>()

    private var currentWorkspaceID: UUID? {
        workspaceManager?.activeWorkspaceID
    }

    private func workspaceID(containing tabID: UUID) -> UUID? {
        workspaceManager?.workspaces.first { workspace in
            workspace.composeTabs.contains { $0.id == tabID }
        }?.id
    }

    private var currentWorkspacePath: String? {
        workspaceManager?.activeWorkspace?.repoPaths.first
    }

    /// Execution root for the Context Builder effort chooser's demand-scoped probe.
    /// Worktree-aware only during a run; the chooser edits future configuration, so the active
    /// workspace root is the honest preview context (the composer's fallback tier).
    var chooserProbeContext: ACPModelParameterProbeContext {
        .init(workspacePath: currentWorkspacePath, agent: selectedAgent, availability: agentAvailabilityContext)
    }

    /// Track which agents are running (for cleanup)
    private var activeAgentRuns: Set<UUID> = []

    /// Token for tab-close listener (to remove on deinit if needed)
    private var tabCloseListenerToken: UUID?
    private var codexModelsSubscriptionTask: Task<Void, Never>?
    private var openCodeModelsSubscriptionTask: Task<Void, Never>?
    private var cursorModelsSubscriptionTask: Task<Void, Never>?
    private var grokBuildModelsSubscriptionTask: Task<Void, Never>?
    private let codexModelPollingService: CodexModelPollingService
    private var hasPreparedForWindowClose = false
    /// Preserve a brief chance to reach the final-context safe boundary while leaving a closing
    /// tab or window, and app termination, enough time to dispose the provider process and its
    /// configuration lease.
    private var closeSettlementGraceNanoseconds: UInt64 = 500_000_000

    // MARK: - Init / Deinit

    init(
        promptManager: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        mcpServer: MCPServerViewModel,
        oracleViewModel: OracleViewModel,
        settingsManager: GlobalSettingsStore = .shared,
        providerFactory: ProviderFactory? = nil,
        codexModelPollingService: CodexModelPollingService = .shared,
        isTabHeldInAnotherWindow: TabHeldInAnotherWindowCheck? = nil
    ) {
        self.promptManager = promptManager
        self.workspaceManager = workspaceManager
        self.mcpServer = mcpServer
        self.oracleViewModel = oracleViewModel
        self.settingsManager = settingsManager
        self.codexModelPollingService = codexModelPollingService
        self.isTabHeldInAnotherWindow = isTabHeldInAnotherWindow
        self.providerFactory = providerFactory ?? { agent, modelString, workspacePath, modelParameterSelections in
            AgentRuntimeProviderService.shared.makeProvider(
                for: agent,
                modelString: modelString,
                workspacePath: workspacePath,
                modelParameterSelections: modelParameterSelections
            )
        }
        refreshAvailableAgents()

        handleWorkspaceSwitch(workspaceManager.activeWorkspace)

        workspaceManager.addWorkspaceDidSwitchListener(label: "discover") { [weak self] workspace in
            guard let self else { return }
            Task { @MainActor in
                self.handleWorkspaceSwitch(workspace)
            }
        }

        workspaceManager.$workspaces
            .sink { [weak self] workspaces in
                guard let self else { return }
                cancelMCPRunsWhoseTargetWasRemoved(workspaces)
                // The manager's own list is still the old one here.
                if let tab = workspaces.first(where: { $0.id == self.shownTab?.workspaceID })?
                    .composeTabs.first(where: { $0.id == self.shownTab?.tabID })
                {
                    show(tab.contextBuilder)
                }
            }
            .store(in: &cancellables)

        // Reload agent/model when recommendations are applied
        NotificationCenter.default.publisher(for: .recommendationsDidApply)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                // If notification includes a workspaceID, only sync if it matches this VM's workspace
                if let targetWorkspaceID = notification.userInfo?["workspaceID"] as? UUID {
                    guard targetWorkspaceID == currentWorkspaceID else { return }
                    // Note: ContextBuilderAgentViewModel uses GlobalSettingsStore directly (no overlay),
                    // so no need to discard - just re-apply from workspace
                }
                applyEffectiveAgentModel()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .agentModelsSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleAgentModelsSettingsDidChange(notification)
            }
            .store(in: &cancellables)

        // Live cross-window sync for computed global settings and persisted model selection
        settingsManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                objectWillChange.send()
                guard !isRestoringState else { return }
                applyEffectiveAgentModel()
            }
            .store(in: &cancellables)

        if let apiSettingsViewModel = promptManager.apiSettingsViewModel {
            // Level-triggered: `agentAvailability` replays the current provider
            // availability on subscription, while the Context Builder validation publishers
            // cover startup verification state that is intentionally not part of that value.
            Publishers.MergeMany([
                apiSettingsViewModel.$agentAvailability.map { _ in () }.eraseToAnyPublisher(),
                apiSettingsViewModel.$isContextBuilderProviderValidationComplete.dropFirst().map { _ in () }.eraseToAnyPublisher(),
                apiSettingsViewModel.$contextBuilderVerifiedCLIProviders.dropFirst().map { _ in () }.eraseToAnyPublisher()
            ])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleAgentProviderAvailabilityChanged()
            }
            .store(in: &cancellables)
        }

        // The model labels are computed on demand, but the view redraws only when this view model
        // changes, which a new Claude Code model list or alias version doesn't do.
        ClaudeDiscoveredModelStore.current.changes
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Observe tab changes from promptManager (single source of truth)
        promptManager.$activeComposeTabID
            .removeDuplicates()
            .sink { [weak self] tabID in
                self?.onTabChanged(tabID)
            }
            .store(in: &cancellables)

        // Register for tab-close events to cancel running tasks before tabs are removed
        tabCloseListenerToken = promptManager.addComposeTabsWillCloseListener { [weak self] tabIDs in
            guard let self else { return }
            await handleComposeTabsWillClose(tabIDs)
        }
        updateDynamicModelPolling(startCursorPolling: false)
    }

    func prepareForWindowClose() {
        guard !hasPreparedForWindowClose else { return }
        hasPreparedForWindowClose = true
        backgroundPlanUIRefreshTask?.cancel()
        backgroundPlanUIRefreshTask = nil
        pendingBackgroundPlanRefreshTabIDs.removeAll()
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        if let tabCloseListenerToken {
            promptManager.removeComposeTabsWillCloseListener(tabCloseListenerToken)
            self.tabCloseListenerToken = nil
        }
        cancellables.removeAll()
    }

    func shutdownForAppTermination() async {
        prepareForWindowClose()
        await joinTeardown(of: cancelRetainedRuns())
    }

    /// The first half of an ordinary window close. Asks everything Context Builder still has in
    /// flight in the window to end: every run the window retains, whichever tab or session it
    /// belongs to and whether or not it still owns its tab, every MCP call that holds a
    /// tab, and every follow-up. It returns without waiting, so the rest of the close can
    /// start before ``joinRunTeardownForWindowClose()`` waits for the runs.
    func cancelRunsForWindowClose() {
        prepareForWindowClose()
        sessions.values.forEach(cancelUnregisteredWork)
        cancelRetainedRuns()
    }

    /// The second half of an ordinary window close. Waits until the runs the first half cancelled
    /// are torn down, so the window stays owned until their providers are disposed. A run whose
    /// end was never requested has no teardown to wait for, and the closing window admits none.
    func joinRunTeardownForWindowClose() async {
        let cancelledRecords = runRegistry.retainedRecordsSnapshot().filter {
            $0.isTerminal || $0.cancellationState != .none
        }
        await joinTeardown(of: cancelledRecords)
    }

    @discardableResult
    private func cancelRetainedRuns() -> [ContextBuilderRunRecord] {
        let records = runRegistry.retainedRecordsSnapshot()
        for record in records where !record.isTerminal {
            cancelRun(
                record,
                waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                deferredWaiterResolution: .snapshot,
                saveHistory: true
            )
        }
        return records
    }

    /// Requests cancellation of what holds a tab outside a registered run: a pending question, the
    /// MCP call that holds it, and a follow-up, without waiting for any of it to stop.
    /// Runs are cancelled through their records.
    private func cancelUnregisteredWork(for session: TabSession) {
        cancelPendingQuestion(for: session)
        if let token = session.operationToken {
            cancelMCPPreparation(forTabID: session.tabID, controlToken: token.id)
        }
        session.backgroundPlanTask?.cancel()
        session.backgroundPlanTask = nil
        session.isBackgroundPlanGenerating = false
        stopFollowUpQueries(in: session)
    }

    @discardableResult
    private func stopFollowUpQueries(in session: TabSession) -> Task<Void, Never>? {
        let queries = session.followUpQueries
        session.followUpQueries.removeAll()
        guard let oracleViewModel, !queries.isEmpty else { return nil }
        return Task { @MainActor in
            for (chat, query) in queries {
                await oracleViewModel.cancelStreaming(in: chat, ifActiveQueryIs: query)
            }
        }
    }

    /// Waits for the teardown of `records`, whose cancellation has been requested.
    private func joinTeardown(of records: [ContextBuilderRunRecord]) async {
        // Provider disposal remains joined because it owns process-family termination and launch-
        // config lease release. The outer run task receives the same bounded grace regardless of
        // whether cancellation first had to wait for a final-context commit.
        let forceSettlementTasks = forceSettlementAfterGrace(of: records)
        // Sweeps records that were already terminal with no teardown scheduled; such a record would
        // otherwise never settle and would hang the join below. Records settled by the cancellation
        // pass are revisited harmlessly because starting teardown is idempotent.
        for record in records where record.isTerminal {
            scheduleRunTeardown(record, cancelExecution: true)
        }
        for record in records {
            await record.awaitTeardownSettlement()
        }
        forceSettlementTasks.forEach { $0.cancel() }
    }

    /// Gives each record the final-context grace and then settles it by force, so that whoever
    /// waits on the records does not wait on a commit, an execution, or a provider start that
    /// ignores cancellation. The caller cancels the returned tasks once its wait is over.
    private func forceSettlementAfterGrace(of records: [ContextBuilderRunRecord]) -> [Task<Void, Never>] {
        records.map { record in
            Task { @MainActor [weak self, weak record] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: closeSettlementGraceNanoseconds)
                guard !Task.isCancelled, let record else { return }
                forceRunSettlementForClose(record)
            }
        }
    }

    private var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager.apiSettingsViewModel?.agentModeAvailabilityContext ?? .current
    }

    private func defaultModelRaw(for agent: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(for: agent, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels)
    }

    private func normalizedSelection(agentRaw: String?, modelRaw: String?) -> AgentModelCatalog.NormalizedAgentSelection {
        AgentModelCatalog.normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    private func resolvedPersistedContextBuilderSelection(workspaceID: UUID? = nil) -> AgentModelCatalog.NormalizedAgentSelection? {
        contextBuilderSelection(in: settingsManager.effectiveAgentModelsProfile(workspaceID: workspaceID ?? currentWorkspaceID))
    }

    private func contextBuilderSelection(in profile: AgentModelsSettingsProfile) -> AgentModelCatalog.NormalizedAgentSelection? {
        let agentRaw = profile.contextBuilderAgentRaw
        // A recommendation needs the checks at launch. A saved choice doesn't.
        guard let apiSettingsViewModel = promptManager.apiSettingsViewModel,
              agentRaw.flatMap(AgentProviderKind.init) != nil
              || apiSettingsViewModel.isContextBuilderProviderValidationComplete
        else {
            return nil
        }
        let modelRaw = agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] }
        return AutoRecommendationEngine.resolveContextBuilderSelection(
            persistedAgentRaw: agentRaw,
            persistedModelRaw: modelRaw,
            availability: apiSettingsViewModel.contextBuilderRestorationAvailabilityContext,
            enabledRecommendationProviders: settingsManager.globalRecommendationProviderFilter()
        )
    }

    /// The agent and model for a run that is about to start. With nothing chosen, it waits for the
    /// checks at launch, because the recommendation needs to know which agents work.
    private func selectionForRun(in profile: AgentModelsSettingsProfile) async throws -> AgentModelCatalog.NormalizedAgentSelection {
        guard let apiSettingsViewModel = promptManager.apiSettingsViewModel else {
            throw ContextBuilderSelectionProblem.launchCheckRunning
        }
        if contextBuilderSelection(in: profile) == nil {
            _ = await APISettingsViewModel.finishes(within: APISettingsViewModel.contextBuilderCheckLimit) {
                await apiSettingsViewModel.checkContextBuilderAgentsForRecommendation()
            }
            try Task.checkCancellation()
            guard apiSettingsViewModel.isContextBuilderProviderValidationComplete else {
                throw ContextBuilderSelectionProblem.launchCheckRunning
            }
        }
        guard let selection = contextBuilderSelection(in: profile) else {
            throw ContextBuilderSelectionProblem.noAgentReady
        }
        let problem = await apiSettingsViewModel.contextBuilderProblemAfterCheck(with: selection)
        try Task.checkCancellation()
        if let problem {
            throw problem
        }
        return selection
    }

    private func handleAgentModelsSettingsDidChange(_ notification: Notification) {
        let scopeRaw = notification.userInfo?[AgentModelsSettingsNotification.scopeKey] as? String
        let workspaceID = notification.userInfo?[AgentModelsSettingsNotification.workspaceIDKey] as? UUID
        if scopeRaw == AgentModelsSettingsNotification.Scope.workspace.rawValue,
           workspaceID != currentWorkspaceID
        {
            return
        }
        applyEffectiveAgentModel()
    }

    private func refreshAvailableAgents() {
        availableAgents = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext)
    }

    private func isModelRawValidForSelectedAgent(_ rawModel: String) -> Bool {
        AgentModelCatalog.isValid(
            rawModel: rawModel,
            for: selectedAgent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    private func handleAgentProviderAvailabilityChanged() {
        refreshAvailableAgents()
        guard let normalized = resolvedPersistedContextBuilderSelection(), normalized.agent != selectedAgent || normalized.modelRaw.caseInsensitiveCompare(selectedModelRaw) != .orderedSame else {
            // The agent that is shown may have been connected or disconnected.
            updateDynamicModelPolling(startCursorPolling: false)
            return
        }
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        isRestoringState = false
        updateDynamicModelPolling()
    }

    private func updateDynamicModelPolling(startCursorPolling: Bool = true) {
        updateCodexModelPolling()
        updateOpenCodeModelPolling()
        updateCursorModelPolling(startPolling: startCursorPolling)
        updateGrokBuildModelPolling(startPolling: startCursorPolling)
    }

    /// A chosen agent stays shown while it's disconnected, but its models aren't looked up then.
    private func isShownAndConnected(_ agent: AgentProviderKind) -> Bool {
        selectedAgent == agent && AgentModelCatalog.isAgentAvailable(agent, availability: agentAvailabilityContext)
    }

    private func updateCodexModelPolling() {
        if isShownAndConnected(.codexExec) {
            startCodexModelsSubscriptionIfNeeded()
        } else {
            stopCodexModelsSubscription()
        }
    }

    private func startCodexModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose, codexModelsSubscriptionTask == nil else { return }
        let codexModelPollingService = codexModelPollingService
        codexModelsSubscriptionTask = Task { [weak self, codexModelPollingService] in
            guard let self else { return }
            let stream = await codexModelPollingService.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard snapshot.isAuthorizedForPublication else { return }
                    self?.codexDynamicModels = snapshot.models
                }
            }
        }
    }

    private func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    #if DEBUG
        func test_startCodexModelsSubscriptionIfNeeded() {
            startCodexModelsSubscriptionIfNeeded()
        }

        /// The agents whose models are looked up.
        var test_agentsWithModelLookup: [AgentProviderKind] {
            [
                (AgentProviderKind.codexExec, codexModelsSubscriptionTask), (.openCode, openCodeModelsSubscriptionTask),
                (.cursor, cursorModelsSubscriptionTask), (.grokBuild, grokBuildModelsSubscriptionTask)
            ].compactMap { $1 == nil ? nil : $0 }
        }

        func test_cancelAndDrainCodexModelsSubscription() async {
            let task = codexModelsSubscriptionTask
            task?.cancel()
            codexModelsSubscriptionTask = nil
            await task?.value
        }
    #endif

    private func updateOpenCodeModelPolling() {
        if isShownAndConnected(.openCode) {
            startOpenCodeModelsSubscriptionIfNeeded()
        } else {
            stopOpenCodeModelsSubscription()
        }
    }

    private func startOpenCodeModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose, openCodeModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        openCodeModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await OpenCodeACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    acpDynamicModelRevision &+= 1
                    handleAgentProviderAvailabilityChanged()
                    syncSelectedACPModelFromRegistryIfNeeded(for: .openCode)
                }
            }
        }
    }

    private func stopOpenCodeModelsSubscription() {
        openCodeModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask = nil
    }

    private func updateCursorModelPolling(startPolling: Bool = true) {
        guard isShownAndConnected(.cursor) else {
            stopCursorModelsSubscription()
            return
        }
        guard startPolling else { return }
        startCursorModelsSubscriptionIfNeeded()
    }

    private func startCursorModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose, cursorModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        cursorModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await CursorACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    acpDynamicModelRevision &+= 1
                    handleAgentProviderAvailabilityChanged()
                    syncSelectedACPModelFromRegistryIfNeeded(for: .cursor)
                }
            }
        }
    }

    private func stopCursorModelsSubscription() {
        cursorModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask = nil
    }

    private func updateGrokBuildModelPolling(startPolling: Bool = true) {
        guard isShownAndConnected(.grokBuild) else {
            stopGrokBuildModelsSubscription()
            return
        }
        guard startPolling else { return }
        startGrokBuildModelsSubscriptionIfNeeded()
    }

    private func startGrokBuildModelsSubscriptionIfNeeded() {
        guard !hasPreparedForWindowClose, grokBuildModelsSubscriptionTask == nil else { return }
        let workspacePath = currentWorkspacePath
        grokBuildModelsSubscriptionTask = Task { [weak self, workspacePath] in
            let stream = await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
            for await _ in stream {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    acpDynamicModelRevision &+= 1
                    handleAgentProviderAvailabilityChanged()
                    syncSelectedACPModelFromRegistryIfNeeded(for: .grokBuild)
                }
            }
        }
    }

    private func stopGrokBuildModelsSubscription() {
        grokBuildModelsSubscriptionTask?.cancel()
        grokBuildModelsSubscriptionTask = nil
    }

    private func syncSelectedACPModelFromRegistryIfNeeded(for agent: AgentProviderKind) {
        guard Self.shouldAdoptDiscoveredPreferredModel(for: agent),
              selectedAgent == agent,
              let providerID = agent.acpProviderID,
              let snapshot = AgentACPModelRegistry.shared.resolvedSnapshot(for: providerID),
              let preferredModelRaw = snapshot.preferredModelRaw
        else {
            return
        }

        let trimmedSelection = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = trimmedSelection.isEmpty
            || trimmedSelection.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder, selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame else { return }

        isRestoringState = true
        selectedModelRaw = preferredModelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: preferredModelRaw, agentKind: agent) ?? .defaultModel
        isRestoringState = false
        persistAgentModelToEffectiveProfile()
    }

    private nonisolated static func shouldAdoptDiscoveredPreferredModel(
        for agent: AgentProviderKind
    ) -> Bool {
        // Grok's default sends no model mutation. Cursor's release catalog is the
        // selection authority, while discovery only reconciles runtime capabilities.
        agent != .grokBuild && agent != .cursor
    }

    #if DEBUG
        @_spi(TestSupport)
        public nonisolated static func test_shouldAdoptDiscoveredPreferredModel(
            for agent: AgentProviderKind
        ) -> Bool {
            shouldAdoptDiscoveredPreferredModel(for: agent)
        }
    #endif

    // MARK: - Tab management

    /// Called when the active tab changes (observed from promptManager)
    private func onTabChanged(_ id: UUID?) {
        guard shownTab?.tabID != id else { return }
        shownTab = nil
        guard let id else {
            clearBindings()
            applyEffectiveAgentModel()
            return
        }
        let session = session(for: id)
        shownTab = currentWorkspaceID.map { WorkspaceSelectionIdentity(workspaceID: $0, tabID: id) }
        show(shownTab.flatMap { workspaceManager?.composeTab(for: $0) }?.contextBuilder ?? ContextBuilderTabConfig())
        loadConfigForSession(session)
        applySessionToBindings(session)
    }

    /// Force-refresh bindings for the active tab even if the tab ID has not changed.
    @MainActor
    func refreshActiveSessionBindings() {
        guard let tabID = currentTabID else {
            clearBindings()
            applyEffectiveAgentModel()
            return
        }
        // Reset guard to allow re-emit when view appears after being hidden.
        shownTab = nil
        onTabChanged(tabID)
    }

    private func session(for tabID: UUID) -> TabSession {
        if let existing = sessions[tabID] {
            return existing
        }
        let newSession = TabSession(tabID: tabID)
        sessions[tabID] = newSession
        return newSession
    }

    /// Whether `session` is still its tab's session and Context Builder has not prepared for
    /// window close. Tab close and workspace switch remove a tab's session without ending work
    /// suspended under it.
    private func isPresentSession(_ session: TabSession) -> Bool {
        !hasPreparedForWindowClose && sessions[session.tabID] === session
    }

    private func loadConfigForSession(_ session: TabSession) {
        guard let manager = workspaceManager,
              manager.composeTab(with: session.tabID) != nil else { return }

        isRestoringState = true
        // Agent/model selection comes from the effective Agent Models profile (global or workspace override).
        let normalizedAgentSelection = resolvedPersistedContextBuilderSelection(
            workspaceID: manager.activeWorkspace?.id ?? currentWorkspaceID
        )

        // Apply agent/model from the effective Agent Models profile when a configured provider is currently available.
        if let normalizedAgentSelection {
            selectedAgent = normalizedAgentSelection.agent
            selectedModelRaw = normalizedAgentSelection.modelRaw
            selectedModel = AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel
        }

        isRestoringState = false
        updateDynamicModelPolling(startCursorPolling: false)
    }

    /// Shows the settings of the tab in front. Another window can change them too.
    private func show(_ settings: ContextBuilderTabConfig) {
        let promptIDs = Set(settings.selectedContextBuilderPromptIDs)
        isRestoringState = true
        if contextBuilderInstructions != settings.instructions {
            contextBuilderInstructions = settings.instructions
        }
        if selectedContextBuilderPromptIDs != promptIDs {
            selectedContextBuilderPromptIDs = promptIDs
        }
        if selectedFollowUpType != settings.followUpType {
            selectedFollowUpType = settings.followUpType
        }
        isRestoringState = false
    }

    private func applySessionToBindings(_ session: TabSession, startCursorPolling: Bool = false) {
        agentLog = session.agentLog
        toolCallCount = session.toolCallCount
        agentRunState = session.agentRunState
        isAgentBusy = session.isAgentBusy
        isCancelling = session.isCancelling
        runHistory = session.runHistory
        runAgentKind = session.lastRunAgentKind
        runModelRaw = session.lastRunModelRaw
        generatedAnswerRoute = session.generatedAnswerRoute
        applyBackgroundPlanBindings(from: session)
        // Per-tab MCP control flag
        isMCPControlledRun = session.isMCPControlledRun
        mcpResponseType = session.mcpResponseType
        mcpPlanModel = session.mcpPlanModel
        // Per-tab clarifying questions state
        pendingAskUser = session.pendingAskUser
        updateDynamicModelPolling(startCursorPolling: startCursorPolling)
    }

    private func clearBindings() {
        isRestoringState = true
        agentLog = []
        toolCallCount = 0
        agentRunState = .idle
        isAgentBusy = false
        isCancelling = false
        runHistory = []
        runAgentKind = nil
        runModelRaw = nil
        generatedAnswerRoute = nil
        // Per-tab plan UI state
        isBackgroundPlanGenerating = false
        backgroundPlanError = nil
        backgroundPlanResponsePreviewText = nil
        backgroundPlanReasoningPreviewText = nil
        // Per-tab MCP control flag
        isMCPControlledRun = false
        mcpResponseType = nil
        mcpPlanModel = nil
        // Per-tab clarifying questions state
        pendingAskUser = nil
        if let normalized = resolvedPersistedContextBuilderSelection() {
            selectedAgent = normalized.agent
            selectedModelRaw = normalized.modelRaw
            selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        }
        contextBuilderInstructions = ""
        selectedContextBuilderPromptIDs = []
        selectedFollowUpType = .plan
        isRestoringState = false
        updateDynamicModelPolling(startCursorPolling: false)
    }

    /// Whether the window's mirrored properties show `session`: it is the visible tab's present
    /// session, and an operation it holds belongs to the workspace the window shows. Updates from
    /// a session the tab no longer uses, or from another workspace's operation, are kept out of
    /// the window's mirrored properties.
    private func isMirroredByWindow(_ session: TabSession) -> Bool {
        guard session.tabID == currentTabID, sessions[session.tabID] === session else { return false }
        guard let workspaceID = session.operationToken?.workspaceID else { return true }
        return workspaceID == workspaceManager?.activeWorkspaceID
    }

    private func updateRuntimeBindings(from session: TabSession) {
        // The tab list shows every tab, not only the one the window mirrors.
        publishActivity(forTabID: session.tabID)
        guard isMirroredByWindow(session) else { return }
        applySessionToBindings(session, startCursorPolling: true)
    }

    /// Lightweight binding update for streaming hot path - only updates agentLog and toolCallCount.
    /// Use this instead of updateRuntimeBindings during streaming to avoid excessive SwiftUI updates.
    /// Note: pendingAskUser and other state changes have their own explicit updateRuntimeBindings calls.
    private func updateAgentLogBinding(from session: TabSession) {
        guard isMirroredByWindow(session) else { return }
        agentLog = session.agentLog
        toolCallCount = session.toolCallCount
    }

    // MARK: - Workspace coordination

    private func handleWorkspaceSwitch(_ workspace: WorkspaceModel?) {
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()

        let activeRecords = sessions.keys.compactMap { runRegistry.activeRecord(tabID: $0) }
        for record in activeRecords where !record.origin.isMCP {
            cancelRun(
                record,
                waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                saveHistory: false
            )
        }

        for session in sessions.values where !session.isMCPControlledRun {
            cancelPendingQuestion(for: session)
            session.backgroundPlanTask?.cancel()
            session.backgroundPlanTask = nil
            stopFollowUpQueries(in: session)
        }
        let tabIDsBeforeSwitch = Set(sessions.keys)
        var sessionsAfterSwitch = sessions.filter(\.value.isMCPControlledRun)
        // A cancelled UI run still has its tail to run, and that tail is what clears its routing
        // policy. Its claim moves to the session that takes the dropped one's place, so the tab
        // admits no other run before then.
        for (tabID, session) in sessions {
            guard let token = session.operationToken, token.origin == .ui, !token.admitsNewUIRun else { continue }
            let replacement = TabSession(tabID: tabID)
            replacement.operationToken = token
            session.operationToken = nil
            sessionsAfterSwitch[tabID] = replacement
        }
        sessions = sessionsAfterSwitch
        for tabID in tabIDsBeforeSwitch.union(sessions.keys) {
            publishActivity(forTabID: tabID)
        }
        tabsHeldAgainstNewRun.formIntersection(sessions.keys)
        shownTab = nil
        clearBindings()
        let retainedMCPRunTabs = Set(activeRecords.filter(\.origin.isMCP).map(\.tabID))
        tabsWithActiveContextBuilderRun.formIntersection(retainedMCPRunTabs)

        guard workspace != nil else { return }
        applyEffectiveAgentModel()
        // Manually trigger tab reload since $activeComposeTabID uses .removeDuplicates()
        // and won't emit if the tab ID hasn't changed. Since we just set shownTab = nil,
        // onTabChanged will reload the current tab's state.
        onTabChanged(promptManager.activeComposeTabID)
    }

    private func cancelMCPRunsWhoseTargetWasRemoved(_ workspaces: [WorkspaceModel]) {
        let workspaceIDs = Set(workspaces.map(\.id))
        for tabID in sessions.keys {
            guard let record = runRegistry.activeRecord(tabID: tabID),
                  let identity = record.mcpConfiguration?.identity
            else { continue }
            // Tab removal is handled by the stable compose-tabs-will-close signal below.
            // A wholesale workspace reload can transiently publish tabs before their
            // memory-only state is flushed, so this broad collection observer only owns
            // true workspace disappearance.
            guard !workspaceIDs.contains(identity.workspaceID) else { continue }
            cancelRun(
                record,
                waiterResolution: .cancellationError,
                saveHistory: false
            )
        }
    }

    // MARK: - Tab Close Cleanup

    /// Called before compose tabs are closed. Ends everything Context Builder has in flight for
    /// those tabs and leaves every other tab's work alone. Teardown stays with each run's record
    /// and is not waited for.
    @MainActor
    private func handleComposeTabsWillClose(_ tabIDs: Set<UUID>) async {
        // Read before the wait below, during which the window can switch to a workspace that has tabs with the same IDs.
        let workspaceID = workspaceManager?.activeWorkspaceID
        // Nothing is admitted to these tabs until their sessions are removed below. A claim made
        // during the wait would lose its session while it ran, and the stored-tab check alone
        // does not refuse one: a stashed tab can be restored before the wait ends.
        for tabID in tabIDs {
            closingTabCounts[tabID, default: 0] += 1
        }
        defer {
            for tabID in tabIDs {
                let remaining = closingTabCounts[tabID, default: 1] - 1
                closingTabCounts[tabID] = remaining > 0 ? remaining : nil
            }
        }
        let cancelledRecords = cancelWork(forClosingTabs: tabIDs)
        // A run whose final-context commit is already claimed keeps its tab's session until that
        // commit reaches its safe boundary or the grace ends. The commit then finishes with the
        // authority it started with, and the run's waiter receives what was committed.
        let committingRecords = cancelledRecords.filter(\.hasDeferredCancellationPending)
        if !committingRecords.isEmpty {
            let forceSettlementTasks = forceSettlementAfterGrace(of: committingRecords)
            for record in committingRecords {
                await record.awaitExecutionSettlement()
            }
            forceSettlementTasks.forEach { $0.cancel() }
        }

        // Removing a tab's session ends the authority of every claim on the tab, so it follows
        // the cancellation above. The tab-change observer updates the bindings when the visible
        // tab is among those closed.
        for tabID in tabIDs {
            sessions.removeValue(forKey: tabID)
            tabsWithActiveContextBuilderRun.remove(tabID)
            if let workspaceID {
                workspaceManager?.tabActivity.removeEntry(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
            }
            publishOperationTokenHold(forTabID: tabID)
        }
    }

    /// Registered runs are found by tab instead of through the tab's session. A superseded record
    /// no longer owns the active slot and can outlive its session, but it still owns a provider,
    /// an execution task, a waiter, and a launch-config lease that tab close must retire.
    private func cancelWork(forClosingTabs tabIDs: Set<UUID>) -> [ContextBuilderRunRecord] {
        var cancelledRecords: [ContextBuilderRunRecord] = []
        for tabID in tabIDs {
            if let session = sessions[tabID] {
                cancelUnregisteredWork(for: session)
            }
            for record in runRegistry.records(tabID: tabID) where !record.isTerminal {
                debugLog("handleComposeTabsWillClose: cancelling run \(record.runID) for tab \(tabID)")
                cancelRun(
                    record,
                    waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                    deferredWaiterResolution: .snapshot,
                    saveHistory: false
                )
                cancelledRecords.append(record)
            }
        }
        return cancelledRecords
    }

    /// Load agent/model defaults from the effective Agent Models profile.
    /// Used during workspace switch to initialize defaults before tab-specific settings are loaded.
    private func applyEffectiveAgentModel(workspaceID: UUID? = nil) {
        guard let normalized = resolvedPersistedContextBuilderSelection(workspaceID: workspaceID) else {
            refreshAvailableAgents()
            return
        }

        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        selectedModel = AgentModel.resolvedModel(forRaw: normalized.modelRaw, agentKind: normalized.agent) ?? .defaultModel
        isRestoringState = false
        refreshAvailableAgents()
        updateDynamicModelPolling(startCursorPolling: false)
    }

    /// The scope a Context Builder pin write lands in. Surfaces capture this at render time and
    /// hand it back, so a menu opened against one scope cannot write into another after an
    /// inheritance change — provider/model can stay identical across that switch, because a new
    /// workspace override profile starts as a copy of the global one.
    var contextBuilderEditingScope: AgentModelsEditingScope {
        if let workspaceID = currentWorkspaceID,
           settingsManager.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode == .useWorkspaceOverrides
        {
            .workspace(workspaceID)
        } else {
            .global
        }
    }

    /// Apply one Context Builder parameter-pin edit, persisting the displayed agent+model choice
    /// atomically when it sets a pin so the pin stays eligible. Resolve the write target from the
    /// current settings authority rather than the cached `@Published` selection. Cross-surface
    /// notifications arrive on a later runloop turn, so the
    /// cache can still describe the menu's old model when another surface has already committed a
    /// newer one. Re-running the normal display resolution also covers a shown recommendation, which
    /// isn't saved, instead of comparing directly against the persisted raw value.
    func setContextBuilderModelParameter(
        _ change: ACPModelParameterPinChange,
        expectedProviderID: ACPProviderID,
        expectedModelRaw: String,
        expectedScope: AgentModelsEditingScope
    ) {
        let scope = contextBuilderEditingScope
        guard change.targets(providerID: expectedProviderID, modelRaw: expectedModelRaw),
              scope == expectedScope,
              let liveSelection = Self.contextBuilderPinWriteSelection(
                  resolvedPersistedContextBuilderSelection(),
                  expectedProviderID: expectedProviderID,
                  expectedModelRaw: expectedModelRaw
              )
        else { return }
        settingsManager.setAgentModelsContextBuilderModelParameter(
            change,
            agentRaw: liveSelection.agent.rawValue,
            modelRaw: liveSelection.modelRaw,
            scope: scope
        )
    }

    private static func contextBuilderPinWriteSelection(
        _ liveSelection: AgentModelCatalog.NormalizedAgentSelection?,
        expectedProviderID: ACPProviderID,
        expectedModelRaw: String
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        guard let liveSelection,
              liveSelection.isPinTarget(providerID: expectedProviderID, modelRaw: expectedModelRaw)
        else { return nil }
        return liveSelection
    }

    #if DEBUG
        static func test_contextBuilderPinWriteSelection(
            liveAgent: AgentProviderKind,
            liveModelRaw: String,
            expectedProviderID: ACPProviderID,
            expectedModelRaw: String
        ) -> AgentModelCatalog.NormalizedAgentSelection? {
            contextBuilderPinWriteSelection(
                .init(agent: liveAgent, modelRaw: liveModelRaw),
                expectedProviderID: expectedProviderID,
                expectedModelRaw: expectedModelRaw
            )
        }
    #endif

    /// The saved parameter pins for the **displayed** Context Builder selection. Display
    /// and probe must agree with the model the chip is mounted for (`selectedModelRaw`), which
    /// differs from the persisted choice while a recommendation is shown.
    var contextBuilderModelParameters: [ACPModelParameterSelection] {
        settingsManager
            .effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
            .contextBuilderModelParameterSelections(for: selectedAgent, modelRaw: selectedModelRaw)
    }

    /// Update the effective Agent Models profile's Context Builder selection.
    private func persistAgentModelToEffectiveProfile() {
        guard !isRestoringState else { return }

        var profile = settingsManager.effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
        profile.contextBuilderAgentRaw = selectedAgent.rawValue
        profile = profile.replacingContextBuilderModel(selectedModelRaw, for: selectedAgent.rawValue)

        let wroteWorkspaceID: UUID? = if let workspaceID = currentWorkspaceID,
                                         settingsManager.workspaceAgentModelsSettings(for: workspaceID).inheritanceMode == .useWorkspaceOverrides
        {
            workspaceID
        } else {
            nil
        }
        if let wroteWorkspaceID {
            settingsManager.setWorkspaceAgentModelsProfile(workspaceID: wroteWorkspaceID, profile: profile)
        } else {
            settingsManager.setGlobalAgentModelsProfile(
                profile,
                contextBuilderWriteIntent: .userInitiated
            )
        }

        // Notify recommendation system that inputs have changed.
        var userInfo: [String: Any] = ["reason": "discoverAgentChanged"]
        if let wroteWorkspaceID {
            userInfo["workspaceID"] = wroteWorkspaceID
        }
        NotificationCenter.default.post(
            name: .recommendationsShouldRefresh,
            object: nil,
            userInfo: userInfo
        )
    }

    @MainActor
    func selectMCPOracles(
        _ requested: [String], workspaceID: UUID, mode: HeadlessMode, oracle: OracleViewModel
    ) async throws -> OracleViewModel.ModelSelectionResult {
        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: workspaceID)
        let selected = try OracleRosterContract.selectAdditionalOracles(
            requested, from: profile.additionalOracleModelRaws ?? [], enabled: profile.additionalOraclesEnabled
        )
        return try await oracle.resolveMCPFollowUpModel(
            mode: mode.mcpModeName, primary: profile.planningModelRaw ?? "", additional: selected
        )
    }

    @MainActor
    func resolveMCPRunAuthority(
        identity: WorkspaceSelectionIdentity,
        nestedTabContext: MCPServerViewModel.TabContextSnapshot,
        workspaceContext: ContextBuilderWorkspaceContext?,
        responseType: String?,
        selectedRoster: ContextBuilderOracleRoster? = nil
    ) async throws -> ContextBuilderResolvedRunAuthority {
        guard nestedTabContext.workspaceID == identity.workspaceID,
              nestedTabContext.tabID == identity.tabID,
              nestedTabContext.frozenLookupContext != nil,
              let manager = workspaceManager,
              let workspace = manager.workspaces.first(where: { $0.id == identity.workspaceID }),
              manager.composeTab(for: identity) != nil
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "The resolved Context Builder workspace or tab is no longer available."]
            )
        }

        #if DEBUG
            await runTestHooks?.validateContextBuilderProviders?()
        #endif
        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: identity.workspaceID)
        let selection = try await selectionForRun(in: profile)
        let behaviorSettings = settingsManager.contextBuilderBehaviorSettings()
        let providerWorkspacePath = workspaceContext?.providerWorkspacePath ?? workspace.repoPaths.first
        guard let providerWorkspacePath else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: Self.missingProviderRootMessage]
            )
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: providerWorkspacePath, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace provider root is unavailable: \(providerWorkspacePath)"]
            )
        }
        let wantsResponse = responseType.flatMap {
            ContextBuilderResponseType(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }?.wantsResponse ?? false
        let runBehavior = ContextBuilderRunBehavior.mcp(
            settings: behaviorSettings,
            wantsResponse: wantsResponse,
            targetIsActive: manager.activeWorkspaceID == identity.workspaceID
        )
        let configuration = ContextBuilderMCPRunConfiguration(
            identity: identity,
            nestedTabContext: nestedTabContext,
            providerWorkspacePath: StandardizedPath.absolute(providerWorkspacePath),
            runBehavior: runBehavior,
            responseType: responseType,
            oracleRoster: selectedRoster ?? ContextBuilderOracleRoster(profile: profile),
            isSystemWorkspace: workspace.isSystemWorkspace
        )
        return ContextBuilderResolvedRunAuthority(
            configuration: configuration,
            agentKind: selection.agent,
            modelRaw: selection.modelRaw,
            modelParameterSelections: profile.contextBuilderModelParameterSelections(
                for: selection.agent,
                modelRaw: selection.modelRaw
            )
        )
    }

    // MARK: - Persistence

    /// Stores one setting in the tab in front. The others can have changed in another window.
    private func store<Value>(_ value: Value, in setting: WritableKeyPath<ContextBuilderTabConfig, Value>) {
        guard !isRestoringState, let shownTab,
              let manager = workspaceManager, var tab = manager.composeTab(for: shownTab) else { return }
        tab.contextBuilder[keyPath: setting] = value
        manager.updateComposeTabStoredOnly(tab, inWorkspaceID: shownTab.workspaceID)
    }

    // MARK: - Run lifecycle

    /// MCP-specific entry point to run Context Builder and await completion.
    /// Returns a snapshot of the final tab state after the run completes.
    /// Note: Sets `isMCPControlledRun = true` to suppress UI auto-generate.
    /// Caller (executeContextBuilder) is responsible for clearing the flag after follow-up generation.
    @MainActor
    func runContextBuilderForMCP(
        authority: ContextBuilderResolvedRunAuthority,
        instructionsOverride: String? = nil,
        planModelName: String? = nil,
        workspaceContext: ContextBuilderWorkspaceContext? = nil,
        mcpControlToken: UUID,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> MCPContextBuilderRunCompletion {
        // A call cancelled while it was still preparing never goes on to register a run.
        guard !hasPreparedForWindowClose, !Task.isCancelled else { throw CancellationError() }
        let configuration = authority.configuration
        let identity = configuration.identity
        let tabID = identity.tabID
        if let workspaceContext {
            guard workspaceContext.tabID == tabID else {
                throw ContextBuilderWorkspaceContextError.missingWorkspace
            }
            try workspaceContext.validateAvailability()
        }
        let session = session(for: tabID)

        try requireMCPControlOwnership(forTabID: tabID, controlToken: mcpControlToken)
        try configuration.oracleRoster.validateWorkspace(isActive: workspaceManager?.activeWorkspaceID == identity.workspaceID)
        session.operationToken?.workspaceID = identity.workspaceID
        session.captureMCPFollowUp(configuration, planModelName: planModelName)
        updateRuntimeBindings(from: session)

        guard runRegistry.activeRecord(tabID: tabID) == nil,
              !session.agentRunState.isRunning,
              !session.isAgentBusy
        else {
            throw Self.tabBusyError
        }

        guard !configuration.isSystemWorkspace,
              workspaceManager?.composeTab(for: identity) != nil
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The target Context Builder workspace is unavailable or cannot run agents."]
            )
        }

        let runAgent = authority.agentKind
        let runModelRaw = authority.modelRaw
        let runID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !hasPreparedForWindowClose,
                      runRegistry.activeRecord(tabID: tabID) == nil,
                      !session.agentRunState.isRunning,
                      !session.isAgentBusy
                else {
                    continuation.resume(throwing: Self.tabBusyError)
                    return
                }

                let ownership = session.beginRunAttempt(source: "contextBuilder.mcp")
                let record = ContextBuilderRunRecord(
                    runID: runID,
                    tabID: tabID,
                    session: session,
                    ownership: ownership,
                    origin: .mcp(controlToken: mcpControlToken),
                    agentKind: runAgent,
                    modelRaw: runModelRaw,
                    modelParameterSelections: authority.modelParameterSelections,
                    workspaceContext: workspaceContext,
                    mcpConfiguration: configuration,
                    continuation: continuation,
                    progressReporter: progressReporter,
                    activityReporter: activityReporter
                )

                guard runRegistry.register(record) else {
                    session.endRunAttempt(ifCurrent: ownership, source: "contextBuilder.mcp.registrationRejected")
                    continuation.resume(throwing: Self.tabBusyError)
                    return
                }
                captureRunStartState(
                    for: session,
                    workspaceContext: workspaceContext,
                    mcpConfiguration: configuration,
                    instructions: instructionsOverride
                )
                session.resetLog()
                session.lastRunAgentKind = runAgent
                session.lastRunModelRaw = runModelRaw
                configureSessionForRegisteredRun(
                    record,
                    startMessage: "Starting \(runAgent.displayName) agent (MCP-initiated)..."
                )

                if Task.isCancelled {
                    finalizeContextBuilderRun(
                        record,
                        outcome: .cancelled,
                        waiterResolution: .cancellationError,
                        cancelExecution: true,
                        saveHistory: true,
                        source: "contextBuilder.mcp.cancelledBeforeLaunch"
                    )
                    return
                }

                launchContextBuilderRun(record)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.cancelMCPContextBuilderRun(runID: runID)
            }
        }
    }

    #if DEBUG
        @MainActor
        func runContextBuilderForMCP(
            tabID: UUID,
            instructionsOverride: String? = nil,
            tokenBudgetOverride: Int? = nil,
            enhancementModeOverride: PromptEnhancementMode? = nil,
            agentOverride: AgentProviderKind? = nil,
            modelOverrideRaw: String? = nil,
            responseType: String? = nil,
            planModelName: String? = nil,
            workspaceContext: ContextBuilderWorkspaceContext? = nil,
            mcpControlToken: UUID,
            progressReporter: ContextBuilderMCPProgressReporter? = nil,
            activityReporter: ContextBuilderMCPActivityReporter? = nil
        ) async throws -> MCPContextBuilderRunCompletion {
            guard let manager = workspaceManager,
                  let workspace = manager.activeWorkspace,
                  let tab = manager.composeTab(with: tabID)
            else { throw ContextBuilderWorkspaceContextError.missingWorkspace }
            let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID)
            var nested = MCPServerViewModel.TabContextSnapshot(
                tabID: tabID,
                windowID: mcpServer.windowID,
                workspaceID: workspace.id,
                promptText: tab.promptText,
                selection: tab.selection,
                selectedMetaPromptIDs: tab.selectedMetaPromptIDs,
                selectedContextBuilderPromptIDs: tab.contextBuilder.selectedContextBuilderPromptIDs,
                tabName: tab.name,
                runID: nil,
                explicitlyBound: true
            )
            nested.frozenLookupContext = .visibleWorkspace
            let resolved = try await resolveMCPRunAuthority(
                identity: identity,
                nestedTabContext: nested,
                workspaceContext: workspaceContext,
                responseType: responseType
            )
            let base = resolved.configuration
            let runBehavior = ContextBuilderRunBehavior(
                tokenBudget: tokenBudgetOverride ?? base.runBehavior.tokenBudget,
                enhancementMode: enhancementModeOverride ?? base.runBehavior.enhancementMode,
                questionTimeoutSeconds: base.runBehavior.questionTimeoutSeconds,
                allowClarifyingQuestions: base.runBehavior.allowClarifyingQuestions,
                automaticFollowUp: nil
            )
            let configuration = ContextBuilderMCPRunConfiguration(
                identity: identity,
                nestedTabContext: nested,
                providerWorkspacePath: base.providerWorkspacePath,
                runBehavior: runBehavior,
                responseType: responseType,
                oracleRoster: base.oracleRoster,
                isSystemWorkspace: base.isSystemWorkspace
            )
            // An explicit agent/model override changes the pin eligibility target, so only a run
            // without overrides keeps the resolved authority's pins; overridden runs re-read the
            // pin for the overridden selection from the effective profile.
            let overrideAgentKind = agentOverride ?? resolved.agentKind
            let overrideModelRaw = modelOverrideRaw ?? resolved.modelRaw
            let overrideSelections = (agentOverride == nil && modelOverrideRaw == nil)
                ? resolved.modelParameterSelections
                : settingsManager
                .effectiveAgentModelsProfile(workspaceID: identity.workspaceID)
                .contextBuilderModelParameterSelections(
                    for: overrideAgentKind,
                    modelRaw: overrideModelRaw
                )
            return try await runContextBuilderForMCP(
                authority: ContextBuilderResolvedRunAuthority(
                    configuration: configuration,
                    agentKind: overrideAgentKind,
                    modelRaw: overrideModelRaw,
                    modelParameterSelections: overrideSelections
                ),
                instructionsOverride: instructionsOverride,
                planModelName: planModelName,
                workspaceContext: workspaceContext,
                mcpControlToken: mcpControlToken,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
        }
    #endif

    private func configureSessionForRegisteredRun(
        _ record: ContextBuilderRunRecord,
        startMessage: String
    ) {
        let session = record.session
        session.recordRunProgress(
            ownership: record.ownership,
            kind: .stageTransition,
            stage: .preparingRuntime
        )
        tabsWithActiveContextBuilderRun.insert(record.tabID)
        session.agentRunState = .running(record.runID)
        session.isCancelling = false
        session.didUserCancelActiveContextBuilderRun = false
        session.isAgentBusy = true
        session.appendLogEntry(
            AgentLogEntry(timestamp: Date(), type: .system, message: startMessage)
        )
        updateRuntimeBindings(from: session)
    }

    private func launchContextBuilderRun(_ record: ContextBuilderRunRecord) {
        let task = Task { @MainActor [weak self, weak record] in
            guard let self, let record else { return }
            var outcome = await performContextBuilderAgentRun(record: record)
            await record.reportProgress(.runFinalization)
            let deferredCancellationPolicy = record.consumeDeferredCancellationAtSafeBoundary()
            if deferredCancellationPolicy != nil {
                outcome = .cancelled
            }
            finalizeContextBuilderRun(
                record,
                outcome: outcome,
                waiterResolution: deferredCancellationPolicy?.waiterResolution ?? .snapshot,
                cancelExecution: false,
                saveHistory: deferredCancellationPolicy?.saveHistory ?? true,
                source: "contextBuilder.execution"
            )
            await restoreToolRestrictions(agent: record.agentKind, runID: record.runID)
            // Until the policy is cleared, a late child of this run could still be routed into
            // the tab, so a UI run keeps its claim up to this point.
            if record.origin == .ui {
                settleUIOperationToken(for: record)
            }
        }
        record.executionTask = task
    }

    private func acceptsEvents(from record: ContextBuilderRunRecord) -> Bool {
        let accepted = runRegistry.acceptsEvents(
            from: record,
            currentSession: sessions[record.tabID]
        )
        #if DEBUG
            if !accepted {
                AgentModePerfDiagnostics.increment(
                    "contextBuilder.run.lifecycle.event.rejected",
                    tabID: record.tabID
                )
            }
        #endif
        return accepted
    }

    private func noteAssistantPreviewChanged(for record: ContextBuilderRunRecord) {
        let preview = record.output.preview
        guard preview != record.lastPublishedPreview else { return }

        if record.lastPublishedPreview == nil {
            publishAssistantPreview(for: record)
            return
        }

        guard record.previewPublicationTask == nil else { return }
        record.previewPublicationTask = Task { @MainActor [weak self, weak record] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, let record else { return }
            record.previewPublicationTask = nil
            guard acceptsEvents(from: record) else { return }
            publishAssistantPreview(for: record)
        }
    }

    private func publishAssistantPreview(for record: ContextBuilderRunRecord) {
        let preview = record.output.preview
        guard preview != record.lastPublishedPreview else { return }
        record.lastPublishedPreview = preview
        if record.session.applyAssistantOutputPreview(preview) {
            updateAgentLogBinding(from: record.session)
        }
    }

    private func flushAssistantPreview(for record: ContextBuilderRunRecord) {
        record.previewPublicationTask?.cancel()
        record.previewPublicationTask = nil
        publishAssistantPreview(for: record)
    }

    @discardableResult
    private func finalizeContextBuilderRun(
        _ record: ContextBuilderRunRecord,
        outcome: ContextBuilderRunTerminalOutcome,
        waiterResolution: ContextBuilderRunWaiterResolution,
        cancelExecution: Bool,
        saveHistory: Bool,
        source: String
    ) -> Bool {
        guard acceptsEvents(from: record) else {
            retireContextBuilderRunRecordWithoutPublishing(
                record,
                waiterResolution: waiterResolution,
                cancelExecution: cancelExecution,
                source: source
            )
            return false
        }
        flushAssistantPreview(for: record)
        guard record.claimTerminal(outcome) else {
            scheduleRunTeardown(record, cancelExecution: cancelExecution)
            return false
        }

        let session = record.session
        session.lastAgentOutput = record.output.fullOutput()

        switch outcome {
        case .completed:
            if !record.origin.isMCP {
                copyAgentOutputToPromptIfEmpty(session: session)
            }
            session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "✓ Context Builder complete! Selection and prompt updated."
                )
            )
        case .cancelled:
            session.appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .system, message: "Cancelled by user")
            )
        case let .failed(message):
            if record.agentKind == .codexExec {
                promptManager.apiSettingsViewModel?.checksCodexBeforeNextRun = true
            }
            session.appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .error, message: message)
            )
        }

        session.agentRunState = outcome.runState
        session.isAgentBusy = false
        session.isCancelling = false
        if outcome == .cancelled {
            session.didUserCancelActiveContextBuilderRun = true
        }
        cancelPendingQuestion(for: session, expectedRunID: record.runID)
        let automaticFollowUp = session.runStartBehavior?.automaticFollowUp
        clearRunStartState(for: session)
        session.endRunAttempt(ifCurrent: record.ownership, source: source)
        runRegistry.releaseActiveSlot(for: record)
        tabsWithActiveContextBuilderRun.remove(record.tabID)

        if saveHistory {
            saveRunToHistory(for: session)
        }

        if outcome == .completed, !session.usedAgentOutputAsPrompt, let automaticFollowUp {
            maybeGenerateAutomaticFollowUp(automaticFollowUp, for: session)
        }

        updateRuntimeBindings(from: session)

        let continuation = record.takeContinuation()
        let completion = MCPContextBuilderRunCompletion(
            runID: record.runID,
            tabID: record.tabID,
            identity: record.mcpConfiguration?.identity,
            agentKind: record.agentKind,
            modelRaw: record.modelRaw,
            terminalDisposition: outcome,
            agentOutput: session.lastAgentOutput,
            usedAgentOutputAsPrompt: session.usedAgentOutputAsPrompt,
            committedTab: record.committedTabSnapshot
        )

        scheduleRunTeardown(record, cancelExecution: cancelExecution)

        switch waiterResolution {
        case .snapshot:
            continuation?.resume(returning: completion)
        case .cancellationError:
            continuation?.resume(throwing: CancellationError())
        }
        return true
    }

    /// Retires records that have lost active ownership before their terminal path runs.
    ///
    /// Superseded/stale records must not publish previews or mutate current tab state. They still own
    /// provider/process resources, continuations, and possibly a registry record, so retirement must always
    /// schedule teardown and resolve any waiter exactly once. A record that already committed
    /// its final context hands its own waiter that exact receipt: the tab was written, whatever
    /// became of the run afterwards.
    private func retireContextBuilderRunRecordWithoutPublishing(
        _ record: ContextBuilderRunRecord,
        waiterResolution: ContextBuilderRunWaiterResolution,
        cancelExecution: Bool,
        joinExecution: Bool = true,
        source: String
    ) {
        record.previewPublicationTask?.cancel()
        record.previewPublicationTask = nil

        let didClaimTerminal = record.claimTerminal(.cancelled)
        record.session.endRunAttempt(ifCurrent: record.ownership, source: "\(source).staleRetirement")
        if runRegistry.releaseActiveSlot(for: record) {
            tabsWithActiveContextBuilderRun.remove(record.tabID)
        }

        let continuation = didClaimTerminal ? record.takeContinuation() : nil
        let completion = MCPContextBuilderRunCompletion(
            runID: record.runID,
            tabID: record.tabID,
            identity: record.mcpConfiguration?.identity,
            agentKind: record.agentKind,
            modelRaw: record.modelRaw,
            terminalDisposition: .cancelled,
            agentOutput: record.output.fullOutput(),
            usedAgentOutputAsPrompt: record.committedTabSnapshot?.usedAgentOutputAsPrompt ?? false,
            committedTab: record.committedTabSnapshot
        )

        scheduleRunTeardown(
            record,
            cancelExecution: cancelExecution,
            joinExecution: joinExecution
        )

        switch waiterResolution {
        case .snapshot:
            continuation?.resume(returning: completion)
        case .cancellationError:
            continuation?.resume(throwing: CancellationError())
        }
    }

    private func scheduleRunTeardown(
        _ record: ContextBuilderRunRecord,
        cancelExecution: Bool,
        joinExecution: Bool = true
    ) {
        guard let payload = record.beginTeardown() else { return }
        if cancelExecution {
            payload.executionTask?.cancel()
        }

        #if DEBUG
            AgentModePerfDiagnostics.increment("contextBuilder.run.teardown.started", tabID: record.tabID)
        #endif

        let disposalTask = Task { @MainActor [record] in
            defer { record.markProviderDisposalFinished() }
            // Disposing a provider whose start is still running does not end that start, which
            // can go on to launch provider work. That work is disposed once the start has
            // finished, and only then is the provider's disposal complete.
            let startOutlivesDisposal = payload.providerStart?.isFinished == false
            await payload.provider?.dispose()
            guard let providerStart = payload.providerStart else { return }
            if startOutlivesDisposal {
                record.markAwaitingProviderStartToDispose()
                await providerStart.waitUntilFinished()
                await payload.provider?.dispose()
            }
            providerStart.discardUnconsumedResult()
        }
        let executionJoinTask: Task<Void, Never>? = if joinExecution {
            Task { @MainActor [record] in
                defer { record.markExecutionTaskFinished() }
                await payload.executionTask?.value
            }
        } else {
            nil
        }
        if executionJoinTask == nil {
            record.markExecutionTaskFinished()
        }

        Task { @MainActor [weak self, record] in
            await disposalTask.value
            await executionJoinTask?.value
            guard let self else { return }
            if runRegistry.removeAfterTeardown(record) {
                #if DEBUG
                    AgentModePerfDiagnostics.increment("contextBuilder.run.teardown.completed", tabID: record.tabID)
                    runTestHooks?.teardownCompleted?(record.runID)
                #endif
            }
        }
    }

    private func forceRunSettlementForClose(_ record: ContextBuilderRunRecord) {
        if let policy = record.consumeDeferredCancellationForClose() {
            retireContextBuilderRunRecordWithoutPublishing(
                record,
                waiterResolution: policy.waiterResolution,
                cancelExecution: true,
                joinExecution: false,
                source: "contextBuilder.appTermination.forceSettlement"
            )
            return
        }
        guard record.isTeardownPending else { return }
        record.stopAwaitingExecutionTaskForClose()
        record.stopAwaitingProviderStartForClose()
    }

    /// If the main prompt area is empty but we have agent output,
    /// copy the agent output to the prompt area so the user can see it.
    /// Sets `session.usedAgentOutputAsPrompt` and returns the extracted agent output.
    @discardableResult
    private func copyAgentOutputToPromptIfEmpty(session: TabSession) -> String? {
        // Preserve the exact accumulated output for MCP/result semantics. The bounded preview
        // is only a fallback for legacy providers that emitted no content chunks.
        let exactOutput = session.lastAgentOutput
        let logPreviewFallback = session.agentLog
            .first { $0.type == .assistant }?
            .message
        let agentOutput = exactOutput ?? logPreviewFallback
        let promptCandidate = exactOutput?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? exactOutput
            : logPreviewFallback

        debugLog("copyAgentOutputToPromptIfEmpty: logCount=\(session.agentLog.count), agentOutput length=\(agentOutput?.count ?? 0)")

        // Store on session for MCP snapshot
        session.lastAgentOutput = agentOutput

        // Reset flag at start
        session.usedAgentOutputAsPrompt = false

        guard let manager = workspaceManager else {
            debugLog("copyAgentOutputToPromptIfEmpty: workspaceManager is nil")
            return agentOutput
        }
        // Text typed a moment ago counts, so the output doesn't replace it.
        manager.storePendingPromptEdit()

        guard var tab = manager.composeTab(with: session.tabID) else {
            debugLog("copyAgentOutputToPromptIfEmpty: tab not found for \(session.tabID)")
            return agentOutput
        }

        let promptEmpty = tab.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        debugLog("copyAgentOutputToPromptIfEmpty: promptText length=\(tab.promptText.count), empty=\(promptEmpty)")

        guard promptEmpty else {
            debugLog("copyAgentOutputToPromptIfEmpty: prompt not empty, skipping")
            return agentOutput
        }

        guard let output = promptCandidate, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            debugLog("copyAgentOutputToPromptIfEmpty: no agent output to copy")
            return agentOutput
        }

        debugLog("copyAgentOutputToPromptIfEmpty: copying agent output to prompt (\(output.count) chars)")
        tab.promptText = output
        // Clear any override since we're putting content directly in the prompt
        tab.contextOverrides.useOverridePrompt = false
        tab.contextOverrides.overridePromptText = ""
        manager.updateComposeTab(tab, markDirty: true)
        session.usedAgentOutputAsPrompt = true

        return agentOutput
    }

    func runContextBuilderAgent() {
        guard let tabID = currentTabID else { return }
        let runID = UUID()
        let workspace = workspace(owning: tabID)

        // The run ID doubles as the token, so the record's own identity is its release key.
        switch claimOperationToken(runID, origin: .ui, forTabID: tabID, workspaceID: workspace?.id) {
        case .claimed:
            break
        case .tabBusyInAnotherWindow:
            // The Run button reflects this window's tabs only, so the press is answered in the
            // tab's log instead of being dropped.
            let session = session(for: tabID)
            session.appendLogEntry(
                AgentLogEntry(timestamp: Date(), type: .system, message: Self.tabBusyMessage)
            )
            session.agentRunState = .failed(Self.tabBusyMessage)
            updateRuntimeBindings(from: session)
            return
        case .windowClosing, .tabUnavailable, .tabBusy:
            debugLog("Run ignored (busy or already running)")
            return
        }
        let session = session(for: tabID)

        guard let workspace, !workspace.isSystemWorkspace else {
            releaseOperationToken(runID, from: session)
            debugLog("Run blocked: no workspace or system workspace active")
            session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "Open a workspace before running Context Builder."
                )
            )
            session.agentRunState = .failed("No workspace open")
            updateRuntimeBindings(from: session)
            return
        }

        session.resetLog()
        session.generatedAnswerRoute = nil
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        applyPlanPreview(to: session)
        clearBackgroundPlanState(forTabID: tabID)
        captureRunStartState(for: session)

        let runAgent = selectedAgent
        let runModelRaw = selectedModelRaw
        // With nothing chosen and no agent ready, the run first has to find its agent.
        let hasAgent = resolvedPersistedContextBuilderSelection(workspaceID: workspace.id) != nil
        session.lastRunAgentKind = hasAgent ? runAgent : nil
        session.lastRunModelRaw = hasAgent ? runModelRaw : nil

        let ownership = session.beginRunAttempt(source: "contextBuilder.ui")
        let record = ContextBuilderRunRecord(
            runID: runID,
            tabID: tabID,
            session: session,
            ownership: ownership,
            origin: .ui,
            agentKind: runAgent,
            modelRaw: runModelRaw,
            modelParameterSelections: settingsManager
                .effectiveAgentModelsProfile(workspaceID: currentWorkspaceID)
                .contextBuilderModelParameterSelections(
                    for: runAgent,
                    modelRaw: runModelRaw
                ),
            providerWorkspacePath: workspace.repoPaths.first
        )

        guard runRegistry.register(record) else {
            session.endRunAttempt(ifCurrent: ownership, source: "contextBuilder.ui.registrationRejected")
            releaseOperationToken(runID, from: session)
            clearRunStartState(for: session)
            debugLog("Run registration rejected for tab \(tabID)")
            return
        }

        configureSessionForRegisteredRun(
            record,
            startMessage: hasAgent
                ? "Starting \(runAgent.displayName) agent..."
                : "Checking which agents are ready..."
        )
        debugLog("Starting run with ID: \(runID)")
        launchContextBuilderRun(record)
    }

    /// Provider stream iteration intentionally remains MainActor-first because AIStreamResult is not Sendable.
    private func performContextBuilderAgentRun(
        record: ContextBuilderRunRecord
    ) async -> ContextBuilderRunTerminalOutcome {
        await AsyncScope.withCleanup({}, cleanup: { [weak self, weak record] in
            guard let self, let record else { return }
            await clearTabContextForAgent(agent: record.agentKind, runID: record.runID)
        }) { [weak self, weak record] in
            guard let self, let record, acceptsEvents(from: record) else { return .cancelled }
            let session = record.session
            let runID = record.runID
            guard let providerWorkspacePath = record.providerWorkspacePath else {
                return .failed(Self.missingProviderRootMessage)
            }
            // A tool call did this before it registered its run.
            if record.origin == .ui {
                let profile = settingsManager.effectiveAgentModelsProfile(
                    workspaceID: session.operationToken?.workspaceID ?? currentWorkspaceID
                )
                do {
                    let selection = try await selectionForRun(in: profile)
                    guard acceptsEvents(from: record) else { return .cancelled }
                    record.useSelection(selection, in: profile)
                    session.lastRunAgentKind = selection.agent
                    session.lastRunModelRaw = selection.modelRaw
                    updateRuntimeBindings(from: session)
                } catch {
                    guard acceptsEvents(from: record), !(error is CancellationError) else { return .cancelled }
                    return .failed((error as? ContextBuilderSelectionProblem)?.message ?? error.localizedDescription)
                }
            }

            debugLog("Starting MCP server for window")
            do {
                try await mcpServer.requireContextBuilderReadiness()
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                debugLog("MCP server failed to start: \(error)")
                return .failed("Failed to start MCP server: \(error.localizedDescription)")
            }
            guard acceptsEvents(from: record) else { return .cancelled }

            do {
                try record.workspaceContext?.validateAvailability()
            } catch {
                return .failed(error.localizedDescription)
            }

            let mcpPreparedMessage: AgentMessage?
            if record.origin.isMCP {
                debugLog("Building MCP-initiated agent message before acquiring the one-shot routing policy")
                do {
                    mcpPreparedMessage = try await buildAgentMessage(
                        for: session,
                        runID: runID,
                        workspaceContext: record.workspaceContext,
                        mcpConfiguration: record.mcpConfiguration,
                        agentKind: record.agentKind
                    )
                } catch {
                    return .failed(error.localizedDescription)
                }
                guard acceptsEvents(from: record) else { return .cancelled }
            } else {
                mcpPreparedMessage = nil
            }

            debugLog("Acquiring headless run lease (gate + policy)...")
            guard let runBehavior = session.runStartBehavior else {
                return .failed(ContextBuilderRunError.missingRunBehavior.localizedDescription)
            }
            let additionalTools = additionalToolsForContextBuilderAgent(runBehavior: runBehavior)
            let windowID = mcpServer.windowID
            let spec = AgentRunSpec(
                type: .discover,
                runID: runID,
                agentKind: record.agentKind,
                modelString: nil,
                windowID: windowID,
                restrictedTools: DiscoverMCPToolPolicy.restrictedTools,
                connectionTTL: ContextBuilderDefaults.mcpBootstrapConnectionTTL
            )

            let policyTabID = record.workspaceContext == nil && record.mcpConfiguration == nil ? record.tabID : nil
            let lease: MCPBootstrapLease
            do {
                lease = try await AgentRunCoordinator.shared.prepareAndInstallPolicy(
                    spec,
                    tabID: policyTabID,
                    additionalTools: additionalTools,
                    reason: "discover-run",
                    gateID: runID
                )
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard acceptsEvents(from: record) else { return .cancelled }
                return .failed("Failed to prepare MCP connection policy: \(error.localizedDescription)")
            }

            guard acceptsEvents(from: record) else {
                await lease.failAndCleanup()
                return .cancelled
            }

            activeAgentRuns.insert(runID)
            if record.workspaceContext != nil || record.mcpConfiguration != nil {
                guard let clientName = record.agentKind.mcpClientNameHint else {
                    await lease.failAndCleanup()
                    return .failed("Failed to identify the nested Context Builder MCP client.")
                }
                queueFrozenTabContext(for: record, clientName: clientName)
            }

            do {
                try record.workspaceContext?.validateAvailability()
            } catch {
                await lease.failAndCleanup()
                return .failed(error.localizedDescription)
            }

            let modelString = record.modelRaw == AgentModel.defaultModel.rawValue ? nil : record.modelRaw
            let provider = providerFactory(
                record.agentKind,
                modelString,
                providerWorkspacePath,
                record.modelParameterSelections
            )
            guard record.installProvider(provider) else {
                await provider.dispose()
                await lease.failAndCleanup()
                return .cancelled
            }
            if let relaunchingProvider = provider as? RelaunchingHeadlessAgentProvider {
                let relaunchAdmissions = ACPFollowUpRespawnAdmissions()
                relaunchingProvider.setRelaunchAdmissionSource { [weak self, weak record] relaunchedRunID in
                    guard let self, let record, relaunchedRunID == record.runID else { return .unavailable }
                    return await armRelaunchAdmission(
                        for: record,
                        issuedBy: relaunchAdmissions,
                        spec: spec,
                        policyTabID: policyTabID,
                        additionalTools: additionalTools
                    )
                }
            }

            do {
                let message: AgentMessage
                if let mcpPreparedMessage {
                    message = mcpPreparedMessage
                } else {
                    debugLog("Building agent message")
                    message = try await buildAgentMessage(
                        for: session,
                        runID: runID,
                        workspaceContext: record.workspaceContext,
                        mcpConfiguration: record.mcpConfiguration,
                        agentKind: record.agentKind
                    )
                    guard acceptsEvents(from: record) else {
                        await lease.failAndCleanup()
                        return .cancelled
                    }
                }

                debugLog("System prompt length: \(message.systemPrompt.count)")
                debugLog("User message length: \(message.userMessage.count)")
                await record.reportProgress(.providerProcessStarting)
                // The routing wait is created before the provider is asked to start. A connection
                // observed before the wait is enrolled still counts, because the waiter keeps the
                // run's first observation.
                // Until the stream consumer takes the wait, each exit cancels it, so that it
                // publishes no route once the execution has left, and does not join it, because
                // it can be suspended in a progress report.
                let routeSettlement = ContextBuilderRouteSettlementCoordinator(
                    maxBufferedTextCharacters: ContextBuilderDefaults.mcpPreRouteBufferedTextCharacterLimit,
                    maxBufferedEventCount: ContextBuilderDefaults.mcpPreRouteBufferedEventLimit
                )
                let routeTask = startContextBuilderRouteWait(
                    record: record,
                    lease: lease,
                    coordinator: routeSettlement
                )
                // The record owns the start, so this wait ends with the run rather than with the
                // provider. Returning cancelled when it does leaves in place a failure the routing
                // wait already published: a run's terminal outcome is claimed once.
                guard let providerStart = record.beginProviderStart({
                    try await provider.streamAgentMessage(message, runID: runID)
                }) else {
                    routeTask.cancel()
                    await lease.failAndCleanup()
                    return .cancelled
                }
                let stream: AsyncThrowingStream<AIStreamResult, Error>
                do {
                    stream = try await providerStart.stream()
                } catch {
                    routeTask.cancel()
                    throw error
                }
                guard !Task.isCancelled, acceptsEvents(from: record) else {
                    routeTask.cancel()
                    await lease.failAndCleanup()
                    return .cancelled
                }
                session.recordRunProgress(
                    ownership: record.ownership,
                    kind: .stageTransition,
                    stage: .running
                )

                let streamOutcome = await consumeContextBuilderProviderStreamWhileAwaitingRoute(
                    stream,
                    record: record,
                    lease: lease,
                    coordinator: routeSettlement,
                    routeTask: routeTask
                )
                guard streamOutcome == .completed else {
                    return streamOutcome
                }
            } catch is CancellationError {
                await lease.failAndCleanup()
                return .cancelled
            } catch {
                await lease.failAndCleanup()
                guard acceptsEvents(from: record) else { return .cancelled }
                return .failed(extractVerboseErrorMessage(from: error))
            }

            guard !Task.isCancelled, acceptsEvents(from: record) else { return .cancelled }
            record.session.lastAgentOutput = record.output.fullOutput()
            let commitResult = await commitTabContextForAgent(record: record)
            let terminalOutcome: ContextBuilderRunTerminalOutcome = if commitResult.outcome == .committed,
                                                                       !acceptsEvents(from: record)
            {
                .cancelled
            } else {
                Self.terminalOutcome(forContextCommitResult: commitResult)
            }
            #if DEBUG
                await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                    runID: runID,
                    event: "context_builder.final_terminal_classification",
                    connectionID: record.finalContextConnectionIDForDiagnostics,
                    fields: [
                        "commit_outcome": String(describing: commitResult.outcome),
                        "terminal_outcome": String(describing: terminalOutcome)
                    ]
                )
            #endif
            return terminalOutcome
        }
    }

    static func terminalOutcome(
        forContextCommitResult result: MCPServerViewModel.ContextBuilderTabContextCommitResult
    ) -> ContextBuilderRunTerminalOutcome {
        switch result.outcome {
        case .committed:
            if result.committedTab != nil {
                .completed
            } else {
                .failed("Context Builder terminal commit did not capture an exact tab snapshot.")
            }
        case .staleOrNoLongerCurrent:
            .cancelled
        case let .missingFinalContext(runID, connectionID):
            .failed(
                "Context Builder final context is missing for run \(runID.uuidString) " +
                    "(connection \(connectionID?.uuidString ?? "none"))."
            )
        case let .failed(message):
            .failed(message)
        }
    }

    /// Starts the run's wait for its provider's MCP connection to be routed to it.
    ///
    /// A route, a lost ownership, and a cancellation settle `coordinator` for the stream consumer.
    /// That consumer exists only once the run's execution has its provider's stream, so a lost
    /// ownership fails the run from here while there is no consumer yet.
    private func startContextBuilderRouteWait(
        record: ContextBuilderRunRecord,
        lease: MCPBootstrapLease,
        coordinator: ContextBuilderRouteSettlementCoordinator
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self, weak record] in
            guard let self, let record else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return
            }
            // The wait has no deadline, so a provider that never connects would otherwise leave
            // a run that looks silent. This only reports; it never ends the wait.
            let watchdogTask = Task { @MainActor [weak self, weak record] in
                do {
                    try await Task.sleep(for: .seconds(ContextBuilderDefaults.mcpRoutingWatchdogSeconds))
                } catch {
                    return
                }
                guard let self, let record,
                      coordinator.isPending,
                      acceptsEvents(from: record)
                else { return }
                let connectionWasObserved = await MCPRoutingWaiter.connectionWasObserved(runID: record.runID)
                guard !Task.isCancelled,
                      !connectionWasObserved,
                      coordinator.isPending,
                      acceptsEvents(from: record)
                else { return }

                await record.reportRoutingProgress(.waitingForChildConnection)
                // Reporting that progress suspends, and the run can end, lose its route, or see its
                // connection arrive meanwhile. A committed route also cleans up its waiter, which
                // then reports no connection, so the lease's terminal outcome is checked too.
                let connectionWasObservedNow = await MCPRoutingWaiter.connectionWasObserved(runID: record.runID)
                let routingOutcome = await lease.currentRoutingTerminalOutcome()
                guard !Task.isCancelled,
                      !connectionWasObservedNow,
                      routingOutcome == nil,
                      acceptsEvents(from: record),
                      coordinator.isPending
                else { return }
                if record.session.appendLogEntry(
                    AgentLogEntry(
                        timestamp: Date(),
                        type: .system,
                        message: "Still waiting for \(record.agentKind.displayName) to open its MCP connection."
                    ),
                    dedupeKey: "context-builder-routing-watchdog-\(record.runID.uuidString)"
                ) {
                    updateAgentLogBinding(from: record.session)
                }
            }
            defer { watchdogTask.cancel() }
            // A cancelled wait can stay suspended in a progress report, so cancellation stops the
            // watchdog at once instead of when the wait returns.
            let outcome = await withTaskCancellationHandler {
                await lease.releaseWhenRoutedIndefinitely(
                    progressReporter: { [weak record] progress in
                        guard let record else { return }
                        let phase: ContextBuilderMCPProgressPhase = switch progress {
                        case .waitingForChildConnection:
                            .waitingForChildConnection
                        case .childConnectionObserved:
                            .childConnectionObserved
                        case .waitingForRouting:
                            .waitingForRouting
                        case .routingConfirmed:
                            .routingConfirmed
                        case .routingTimeoutBeforeConnection:
                            .routingTimeoutBeforeConnection
                        case .routingTimeoutAfterConnection:
                            .routingTimeoutAfterConnection
                        }
                        await record.reportRoutingProgress(phase)
                    }
                )
            } onCancel: {
                watchdogTask.cancel()
            }
            debugLog("Routing result for run \(record.runID): outcome=\(outcome)")

            switch outcome {
            case .routed:
                guard coordinator.settle(.routed) else { return }
                await record.beginProviderStreamProgress()
                // Reporting that progress suspends, and the run can end meanwhile. A route is
                // published only for a run that is still current.
                guard !Task.isCancelled, acceptsEvents(from: record) else { return }
                await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
            case .failed:
                // An execution that is already leaving cancels this task before its own lease
                // cleanup signals this failure, and ends the run itself.
                guard coordinator.settle(.routingOwnershipLost),
                      !Task.isCancelled,
                      record.isAwaitingProviderStartResult
                else { return }
                failContextBuilderRunAfterRoutingOwnershipLoss(record)
            case .cancelled:
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            case .timedOutBeforeConnection, .timedOutAfterConnection:
                // The indefinite Context Builder path never schedules elapsed-time deadlines.
                _ = coordinator.settle(.routingOwnershipLost)
            }
        }
    }

    private func failContextBuilderRunAfterRoutingOwnershipLoss(_ record: ContextBuilderRunRecord) {
        let agentDisplayName = record.agentKind.displayName
        failContextBuilderRunFromRouteWait(
            record,
            failure: .routingFailed(
                agentDisplayName: agentDisplayName,
                clientName: record.agentKind.mcpClientNameHint ?? agentDisplayName
            ),
            source: "contextBuilder.routingOwnershipLost"
        )
    }

    /// Ends a run from its routing wait. The lease cleared the run's policy and routing state
    /// before it reported the wait's outcome, so nothing can route to the run any more. Finalizing
    /// publishes the failure without waiting for the provider, and the teardown it schedules
    /// cancels the run's execution and disposes that provider.
    private func failContextBuilderRunFromRouteWait(
        _ record: ContextBuilderRunRecord,
        failure: ContextBuilderMCPRoutingError,
        source: String
    ) {
        finalizeContextBuilderRun(
            record,
            outcome: .failed(failure.localizedDescription),
            waiterResolution: .snapshot,
            cancelExecution: true,
            saveHistory: true,
            source: source
        )
    }

    private func consumeContextBuilderProviderStreamWhileAwaitingRoute(
        _ stream: AsyncThrowingStream<AIStreamResult, Error>,
        record: ContextBuilderRunRecord,
        lease: MCPBootstrapLease,
        coordinator: ContextBuilderRouteSettlementCoordinator,
        routeTask: Task<Void, Never>
    ) async -> ContextBuilderRunTerminalOutcome {
        let streamTask = Task { @MainActor [weak self, weak record] in
            guard let self, let record else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return ContextBuilderRunTerminalOutcome.cancelled
            }
            return await consumeContextBuilderProviderStream(
                stream,
                record: record,
                lease: lease,
                coordinator: coordinator
            )
        }

        return await withTaskCancellationHandler {
            let settlement = await coordinator.waitForSettlement()

            switch settlement {
            case .routed:
                let streamOutcome = await streamTask.value
                _ = await routeTask.value
                return streamOutcome
            case .completedWithoutRoute:
                routeTask.cancel()
                _ = await routeTask.value
                replayBufferedProviderEvents(
                    from: coordinator,
                    record: record,
                    reportDiscoveryActivity: false
                )
                let clientName = record.agentKind.mcpClientNameHint ?? record.agentKind.displayName
                return .failed(
                    ContextBuilderMCPRoutingError.completedWithoutRoute(
                        agentDisplayName: record.agentKind.displayName,
                        clientName: clientName
                    ).localizedDescription
                )
            case let .failedWithoutRoute(message):
                routeTask.cancel()
                _ = await routeTask.value
                replayBufferedProviderEvents(
                    from: coordinator,
                    record: record,
                    reportDiscoveryActivity: false
                )
                return .failed(message)
            case .routingOwnershipLost:
                streamTask.cancel()
                _ = await streamTask.value
                _ = await routeTask.value
                let clientName = record.agentKind.mcpClientNameHint ?? record.agentKind.displayName
                return .failed(
                    ContextBuilderMCPRoutingError.routingFailed(
                        agentDisplayName: record.agentKind.displayName,
                        clientName: clientName
                    ).localizedDescription
                )
            case .cancelled:
                streamTask.cancel()
                routeTask.cancel()
                _ = await streamTask.value
                _ = await routeTask.value
                return .cancelled
            }
        } onCancel: {
            streamTask.cancel()
            routeTask.cancel()
            Task { @MainActor in
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            }
        }
    }

    private func consumeContextBuilderProviderStream(
        _ stream: AsyncThrowingStream<AIStreamResult, Error>,
        record: ContextBuilderRunRecord,
        lease: MCPBootstrapLease,
        coordinator: ContextBuilderRouteSettlementCoordinator
    ) async -> ContextBuilderRunTerminalOutcome {
        let session = record.session

        do {
            for try await result in stream {
                #if DEBUG
                    await runTestHooks?.beforeProcessingProviderEvent?(result, record.runID)
                #endif
                guard !Task.isCancelled, acceptsEvents(from: record) else {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                    return .cancelled
                }
                if case .rejected = session.recordRunProgress(
                    ownership: record.ownership,
                    kind: .providerEvent,
                    stage: .running
                ) {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                    return .cancelled
                }

                // Retry and child-process lifecycle notifications are ordinary stream events.
                // Only termination of this outer stream is authoritative before routing commits.
                if coordinator.isPending {
                    coordinator.appendWhilePending(result)
                } else if coordinator.isRouted {
                    var activity = replayBufferedProviderEvents(
                        from: coordinator,
                        record: record,
                        reportDiscoveryActivity: true
                    )
                    activity.append(contentsOf: record.captureProviderActivity(result))
                    processContextBuilderProviderEvent(result, record: record)
                    await record.reportProviderActivity(activity)
                } else {
                    #if DEBUG
                        runTestHooks?.providerEventDisposition?(result, record.runID, false)
                    #endif
                    return .cancelled
                }
                #if DEBUG
                    runTestHooks?.providerEventDisposition?(result, record.runID, true)
                #endif
            }
        } catch is CancellationError {
            _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
            return .cancelled
        } catch {
            guard acceptsEvents(from: record) else {
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return .cancelled
            }
            let message = extractVerboseErrorMessage(from: error)
            _ = coordinator.settle(.failedWithoutRoute(message))
            return .failed(message)
        }

        guard coordinator.isPending else { return .completed }
        if let currentRoutingOutcome = await lease.currentRoutingTerminalOutcome() {
            switch currentRoutingOutcome {
            case .routed:
                if coordinator.settle(.routed) {
                    await record.beginProviderStreamProgress()
                    await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
                }
                return .completed
            case .failed:
                _ = coordinator.settle(.routingOwnershipLost)
                return .completed
            case .cancelled:
                _ = coordinator.settle(ContextBuilderRouteSettlementCoordinator.Settlement.cancelled)
                return .cancelled
            case .timedOutBeforeConnection, .timedOutAfterConnection:
                break
            }
        }

        guard coordinator.isPending else { return .completed }
        switch await lease.resolveRouteAuthorityAtProviderCompletion() {
        case .committed:
            if coordinator.settle(.routed) {
                await record.beginProviderStreamProgress()
                await handleContextBuilderRouteCommitted(coordinator: coordinator, record: record)
            }
        case .revocationFenced:
            _ = coordinator.settle(.completedWithoutRoute)
        }
        return .completed
    }

    private func handleContextBuilderRouteCommitted(
        coordinator: ContextBuilderRouteSettlementCoordinator,
        record: ContextBuilderRunRecord
    ) async {
        let activity = replayBufferedProviderEvents(
            from: coordinator,
            record: record,
            reportDiscoveryActivity: true
        )
        record.finalContextConnectionIDForDiagnostics =
            mcpServer.contextBuilderFinalContextConnectionID(runID: record.runID)
        record.session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: .system,
                message: record.origin.isMCP
                    ? "\(record.agentKind.displayName) connected via MCP, analyzing workspace..."
                    : "\(record.agentKind.displayName) connected, analyzing workspace..."
            )
        )
        updateRuntimeBindings(from: record.session)
        await record.reportProviderActivity(activity)
    }

    @discardableResult
    private func replayBufferedProviderEvents(
        from coordinator: ContextBuilderRouteSettlementCoordinator,
        record: ContextBuilderRunRecord,
        reportDiscoveryActivity: Bool
    ) -> [ContextBuilderRunRecord.ProviderActivity] {
        let buffered = coordinator.drainBufferedEvents()
        var activity: [ContextBuilderRunRecord.ProviderActivity] = []
        for event in buffered.events {
            if reportDiscoveryActivity {
                activity.append(contentsOf: record.captureProviderActivity(event))
            }
            processContextBuilderProviderEvent(event, record: record)
        }
        if buffered.droppedTextCharacterCount > 0 || buffered.droppedNonterminalEventCount > 0 {
            let details = [
                buffered.droppedTextCharacterCount > 0
                    ? "\(buffered.droppedTextCharacterCount) characters of early provider payload"
                    : nil,
                buffered.droppedNonterminalEventCount > 0
                    ? "\(buffered.droppedNonterminalEventCount) early provider events"
                    : nil
            ].compactMap(\.self).joined(separator: " and ")
            if record.session.appendLogEntry(
                AgentLogEntry(
                    timestamp: Date(),
                    type: .system,
                    message: "Dropped \(details) while waiting for MCP routing."
                )
            ) {
                updateAgentLogBinding(from: record.session)
            }
        }
        return activity
    }

    private func processContextBuilderProviderEvent(
        _ result: AIStreamResult,
        record: ContextBuilderRunRecord
    ) {
        let session = record.session
        debugLog("Received stream result type: \(result.type)")

        if result.type == "content" {
            if record.output.append(result.text ?? "", messageID: result.contentMessageID) {
                noteAssistantPreviewChanged(for: record)
            }
            return
        }

        if result.type == "final_content" {
            if let finalContent = result.text,
               record.output.replace(with: finalContent)
            {
                noteAssistantPreviewChanged(for: record)
            }
            return
        }

        flushAssistantPreview(for: record)
        if let mapping = mapStreamResultToLogEntry(result),
           session.appendLogEntry(mapping.entry, dedupeKey: mapping.dedupeKey)
        {
            updateAgentLogBinding(from: session)
        }
    }

    func cancelAgentRun() async {
        guard let tabID = currentTabID,
              let record = runRegistry.activeRecord(tabID: tabID)
        else { return }
        cancelRun(record, waiterResolution: .snapshot, saveHistory: true)
    }

    /// Cancel all active discovery runs and background plan generation (used before workspace switches).
    @MainActor
    func cancelAllActiveRuns() async {
        let activeTabs = tabsWithActiveContextBuilderRun.union(tabsWithActivePlanGeneration)
        guard !activeTabs.isEmpty else { return }

        for tabID in activeTabs {
            guard let session = sessions[tabID] else { continue }

            if session.isBackgroundPlanGenerating {
                session.backgroundPlanTask?.cancel()
                session.backgroundPlanTask = nil
                session.isBackgroundPlanGenerating = false
                updateRuntimeBindings(from: session)
                await stopFollowUpQueries(in: session)?.value
            }

            if let record = runRegistry.activeRecord(tabID: tabID) {
                cancelRun(
                    record,
                    waiterResolution: record.origin.isMCP ? .cancellationError : .snapshot,
                    saveHistory: true
                )
            }
        }
    }

    /// Cancel a MCP-triggered discovery run by runID.
    @MainActor
    func cancelMCPContextBuilderRun(runID: UUID) async {
        guard let record = runRegistry.record(runID: runID), record.origin.isMCP else {
            debugLog("cancelMCPContextBuilderRun: no active MCP record for runID \(runID)")
            return
        }
        cancelRun(
            record,
            waiterResolution: .cancellationError,
            deferredWaiterResolution: .snapshot,
            saveHistory: true
        )
    }

    /// Cancel a MCP-triggered discovery run by tab ID.
    @MainActor
    func cancelMCPContextBuilderRun(forTabID tabID: UUID) async {
        guard let record = runRegistry.activeRecord(tabID: tabID), record.origin.isMCP else {
            debugLog("cancelMCPContextBuilderRun: no active MCP record for tabID \(tabID)")
            return
        }
        cancelRun(
            record,
            waiterResolution: .cancellationError,
            deferredWaiterResolution: .snapshot,
            saveHistory: true
        )
    }

    private func cancelRun(
        _ record: ContextBuilderRunRecord,
        waiterResolution: ContextBuilderRunWaiterResolution,
        deferredWaiterResolution: ContextBuilderRunWaiterResolution? = nil,
        saveHistory: Bool
    ) {
        let deferredSettlementPolicy = ContextBuilderRunCancellationSettlementPolicy(
            waiterResolution: deferredWaiterResolution ?? waiterResolution,
            saveHistory: saveHistory
        )
        switch record.requestCancellation(deferredSettlementPolicy: deferredSettlementPolicy) {
        case .settleImmediately:
            guard acceptsEvents(from: record) else {
                retireContextBuilderRunRecordWithoutPublishing(
                    record,
                    waiterResolution: waiterResolution,
                    cancelExecution: true,
                    source: "contextBuilder.cancel.staleRetirement"
                )
                return
            }
            _ = beginCancellation(forTabID: record.tabID)
            debugLog("Cancel requested for run \(record.runID) tab \(record.tabID)")
            finalizeContextBuilderRun(
                record,
                outcome: .cancelled,
                waiterResolution: waiterResolution,
                cancelExecution: true,
                saveHistory: saveHistory,
                source: "contextBuilder.cancel"
            )
        case .deferredUntilFinalContextCommitCompletes:
            _ = beginCancellation(forTabID: record.tabID)
            debugLog("Cancel deferred until final context commit completes for run \(record.runID)")
        case .alreadyRequested:
            debugLog("Cancel already requested for run \(record.runID)")
        case .terminal:
            debugLog("Cancel ignored for terminal run \(record.runID)")
        }
    }

    @discardableResult
    func beginCancellation(forTabID tabID: UUID? = nil) -> Bool {
        let session: TabSession? = if let tabID {
            sessions[tabID]
        } else {
            activeSession
        }
        guard let session else { return false }
        if session.isCancelling {
            return false
        }
        session.isCancelling = true
        session.didUserCancelActiveContextBuilderRun = true
        updateRuntimeBindings(from: session)
        return true
    }

    // MARK: - MCP tool restrictions

    private func additionalToolsForContextBuilderAgent(
        runBehavior: ContextBuilderRunBehavior
    ) -> Set<String>? {
        runBehavior.allowClarifyingQuestions ? DiscoverMCPToolPolicy.grantedTools : nil
    }

    private func restoreToolRestrictions(agent: AgentProviderKind, runID: UUID) async {
        debugLog("Clearing leftover client restriction policy (if any) for runID=\(runID)")
        guard let clientName = agent.mcpClientNameHint else {
            debugLog("No client hint available; nothing to clear")
            return
        }
        let windowID = await MainActor.run { self.mcpServer.windowID }
        await ServerNetworkManager.shared.clearClientConnectionPolicy(
            for: clientName,
            windowID: windowID,
            runID: runID
        )
        debugLog("Cleared client restriction policy for \(clientName) runID=\(runID)")
    }

    // MARK: - Tab-scoped MCP integration

    private func snapshotAndWorkspace(for tabID: UUID) -> (ComposeTabState, UUID?)? {
        guard let manager = workspaceManager else { return nil }
        let base = manager.composeTab(with: tabID)
        let name = base?.name ?? "Tab"
        let snapshot = manager.collectComposeTabSnapshot(name: name, base: base)
        let workspaceID = manager.workspaces.first(where: { workspace in
            workspace.composeTabs.contains(where: { $0.id == tabID })
        })?.id
        return (snapshot, workspaceID)
    }

    // REMOVED: installTabContextForAgent functions
    // Tab context is now installed automatically by the routing layer via connection policy

    // REMOVED: waitForConnectionID - use MCPBootstrapLease.releaseWhenRouted instead

    // REMOVED: resolveConnectionID - routing layer handles this now

    /// Finds connection IDs for a runID that belong to the specified agent type.
    /// This filters out host MCP connections (e.g., Claude Desktop) that may share
    /// the same runID, ensuring we only terminate the spawned agent connection.
    @MainActor
    private func agentConnectionIDs(for runID: UUID, agent: AgentProviderKind) async -> [UUID] {
        guard let agentClientName = agent.mcpClientNameHint else { return [] }

        // Get all connection candidates for this run
        let candidateIDs = mcpServer.connectionIDs(forRunID: runID)
        guard !candidateIDs.isEmpty else { return [] }

        // Filter by client name via ServerNetworkManager
        var matches: [UUID] = []
        for cid in candidateIDs {
            let clientName = await ServerNetworkManager.shared.clientIdentifier(forConnection: cid)
            if clientName == agentClientName {
                matches.append(cid)
            }
        }
        debugLog("agentConnectionIDs: runID=\(runID) agent=\(agentClientName) candidates=\(candidateIDs.count) matches=\(matches.count)")
        return matches
    }

    /// Retains the exact committed tab snapshot on the owning run record and, in DEBUG, notifies
    /// the test capture hook at the precise commit seam. Both the synthetic-routing and real
    /// final-context commits route through here so the observable commit provenance is identical
    /// across paths. It is synchronous so that the real commit can retain its receipt in the turn
    /// that writes the tab. Returns false without notifying when retention fails.
    private func retainCommittedTabSnapshot(
        _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot,
        on record: ContextBuilderRunRecord
    ) -> Bool {
        guard record.installCommittedTabSnapshot(snapshot) else { return false }
        #if DEBUG
            runTestHooks?.committedTabSnapshotCaptured?(record.runID, snapshot)
        #endif
        return true
    }

    /// DEBUG diagnostics for a snapshot the record refused, and the test seam that follows one it
    /// retained.
    private func noteCommittedTabSnapshotRetention(
        _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot,
        on record: ContextBuilderRunRecord,
        retained: Bool
    ) async {
        #if DEBUG
            guard retained else {
                let recordWorkspaceName = workspaceManager?.workspaces.first(where: {
                    $0.composeTabs.contains(where: { $0.id == record.tabID })
                })?.name ?? "unknown"
                let snapshotWorkspaceName = workspaceManager?.workspaces.first(where: {
                    $0.composeTabs.contains(where: { $0.id == snapshot.identity.tabID })
                })?.name ?? "unknown"
                await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                    runID: record.runID,
                    event: "context_builder.commit_retain_rejected",
                    fields: [
                        "snapshot_nested_run_id": snapshot.nestedRunID.uuidString,
                        "snapshot_identity_tab_id": snapshot.identity.tabID.uuidString,
                        "snapshot_identity_workspace_id": snapshot.identity.workspaceID.uuidString,
                        "snapshot_workspace_name": snapshotWorkspaceName,
                        "record_tab_id": record.tabID.uuidString,
                        "record_workspace_name": recordWorkspaceName,
                        "already_installed": String(record.committedTabSnapshot != nil)
                    ]
                )
                return
            }
            await runTestHooks?.afterCommittedTabSnapshotCaptured?(record.runID, snapshot)
        #endif
    }

    private func commitTabContextForAgent(
        record: ContextBuilderRunRecord
    ) async -> MCPServerViewModel.ContextBuilderTabContextCommitResult {
        let runID = record.runID
        let agent = record.agentKind
        guard activeAgentRuns.contains(runID), acceptsEvents(from: record) else {
            debugLog("commitTabContextForAgent: runID=\(runID) not active, skipping")
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }
        debugLog("commitTabContextForAgent: runID=\(runID)")

        let windowID = mcpServer.windowID
        let agentClientName = agent.mcpClientNameHint
        guard let finalContextConnectionID = mcpServer.contextBuilderFinalContextConnectionID(runID: runID) else {
            #if DEBUG
                if runTestHooks?.allowSyntheticRoutingWithoutFinalContext == true {
                    guard let manager = workspaceManager else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .failed("Context Builder workspace manager is unavailable."),
                            committedTab: nil
                        )
                    }
                    let matches = manager.workspaces.compactMap { workspace -> WorkspaceSelectionIdentity? in
                        workspace.composeTabs.contains(where: { $0.id == record.tabID })
                            ? WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: record.tabID)
                            : nil
                    }
                    guard matches.count == 1,
                          let identity = matches.first,
                          var tab = manager.composeTab(for: identity),
                          activeAgentRuns.contains(runID),
                          acceptsEvents(from: record),
                          record.claimFinalContextCommit(),
                          activeAgentRuns.remove(runID) != nil
                    else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .staleOrNoLongerCurrent,
                            committedTab: nil
                        )
                    }
                    var usedAgentOutputAsPrompt = false
                    if tab.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let promptFallback = record.session.lastAgentOutput,
                       !promptFallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        tab.promptText = promptFallback
                        tab.contextOverrides.useOverridePrompt = false
                        tab.contextOverrides.overridePromptText = ""
                        guard manager.updateComposeTabStoredOnly(
                            tab,
                            inWorkspaceID: identity.workspaceID
                        ) else {
                            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                                outcome: .failed("Context Builder could not store its prompt fallback."),
                                committedTab: nil
                            )
                        }
                        usedAgentOutputAsPrompt = true
                    }
                    record.session.usedAgentOutputAsPrompt = usedAgentOutputAsPrompt
                    let snapshot = MCPServerViewModel.ContextBuilderCommittedTabSnapshot(
                        identity: identity,
                        nestedRunID: runID,
                        tab: tab,
                        selectionRevision: manager.selectionRevisionForMCP(
                            workspaceID: identity.workspaceID,
                            tabID: identity.tabID
                        ),
                        usedAgentOutputAsPrompt: usedAgentOutputAsPrompt
                    )
                    let retained = retainCommittedTabSnapshot(snapshot, on: record)
                    await noteCommittedTabSnapshotRetention(snapshot, on: record, retained: retained)
                    guard retained else {
                        return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                            outcome: .failed("Context Builder could not retain its committed tab snapshot."),
                            committedTab: nil
                        )
                    }
                    return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .committed,
                        committedTab: snapshot
                    )
                }
            #endif
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .missingFinalContext(
                    runID: runID,
                    connectionID: record.finalContextConnectionIDForDiagnostics
                ),
                committedTab: nil
            )
        }
        record.finalContextConnectionIDForDiagnostics = finalContextConnectionID
        let initiallyDetached = mcpServer.isDetachedContextBuilderConnection(
            connectionID: finalContextConnectionID,
            runID: runID
        )
        guard activeAgentRuns.contains(runID), acceptsEvents(from: record) else {
            mcpServer.discardDetachedContextBuilderTabContext(runID: runID)
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }

        var contextCommitResult: MCPServerViewModel.ContextBuilderTabContextCommitResult?
        var drainOutcome: ContextBuilderResponseDeliveryDrainOutcome = .failed
        let finalizedConnections = await ContextBuilderChildConnectionFinalizer.finalize(
            connectionIDs: [finalContextConnectionID],
            awaitResponseDeliveryDrain: { cid in
                #if DEBUG
                    let drainStartedAt = ProcessInfo.processInfo.systemUptime
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.response_drain_start",
                        connectionID: cid,
                        fields: ["initially_detached": String(initiallyDetached)]
                    )
                #endif
                var rawDrainResult: Bool?
                drainOutcome = await ContextBuilderResponseDeliveryDrainResolver.resolve(
                    initiallyDetached: initiallyDetached,
                    awaitDrain: {
                        let result = await ServerNetworkManager.shared.waitUntilResponseDeliveryDrained(
                            for: cid
                        )
                        rawDrainResult = result
                        #if DEBUG
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.response_drain_raw_result",
                                connectionID: cid,
                                fields: [
                                    "duration_ms": String(format: "%.3f", (
                                        ProcessInfo.processInfo.systemUptime - drainStartedAt
                                    ) * 1000),
                                    "result": String(result)
                                ]
                            )
                        #endif
                        return result
                    },
                    isAuthoritativeDetached: {
                        mcpServer.isDetachedContextBuilderConnection(
                            connectionID: cid,
                            runID: runID
                        )
                    },
                    awaitTeardownPublication: {
                        #if DEBUG
                            let handoffStartedAt = ProcessInfo.processInfo.systemUptime
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.handoff_wait_start",
                                connectionID: cid,
                                fields: [
                                    "timeout_seconds": String(
                                        ContextBuilderDefaults.peerEOFDetachmentHandoffTimeoutSeconds
                                    )
                                ]
                            )
                        #endif
                        let publication = await mcpServer.contextBuilderTeardownPublicationCoordinator.wait(
                            runID: runID,
                            connectionID: cid,
                            timeoutSeconds: ContextBuilderDefaults.peerEOFDetachmentHandoffTimeoutSeconds
                        )
                        #if DEBUG
                            await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                                runID: runID,
                                event: "context_builder.handoff_wait_resolved",
                                connectionID: cid,
                                fields: [
                                    "duration_ms": String(format: "%.3f", (
                                        ProcessInfo.processInfo.systemUptime - handoffStartedAt
                                    ) * 1000),
                                    "source": publication.diagnosticSource
                                ]
                            )
                        #endif
                        return publication
                    }
                )
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.response_drain_result",
                        connectionID: cid,
                        fields: [
                            "duration_ms": String(format: "%.3f", (
                                ProcessInfo.processInfo.systemUptime - drainStartedAt
                            ) * 1000),
                            "final_outcome": String(describing: drainOutcome),
                            "raw_result": rawDrainResult.map(String.init) ?? "not_attempted"
                        ]
                    )
                #endif
                return drainOutcome.succeeded
            },
            commitContext: { [weak self, weak record] cid in
                guard let self, let record,
                      activeAgentRuns.contains(runID),
                      acceptsEvents(from: record)
                else {
                    contextCommitResult = MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .staleOrNoLongerCurrent,
                        committedTab: nil
                    )
                    return false
                }
                let didClaimCommit = record.claimFinalContextCommit()
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.commit_claim",
                        connectionID: cid,
                        fields: ["claimed": String(didClaimCommit)]
                    )
                #endif
                guard didClaimCommit else {
                    contextCommitResult = MCPServerViewModel.ContextBuilderTabContextCommitResult(
                        outcome: .staleOrNoLongerCurrent,
                        committedTab: nil
                    )
                    return false
                }
                var retainedReceipt = false
                let result = await mcpServer.commitContextBuilderTabContext(
                    connectionID: cid,
                    expectedRunID: runID,
                    authority: MCPServerViewModel.ContextBuilderCommitAuthority(
                        ownsCommit: { [weak self, weak record] in
                            guard let self, let record else { return false }
                            return acceptsEvents(from: record)
                        },
                        didWriteTab: { [weak self, weak record] committedTab in
                            guard let self, let record else { return }
                            retainedReceipt = retainCommittedTabSnapshot(committedTab, on: record)
                        }
                    ),
                    progressReporter: record.progressReporter,
                    deferRunMappingCleanupUntilCaller: true,
                    promptFallback: record.session.lastAgentOutput
                )
                contextCommitResult = result
                #if DEBUG
                    await ServerNetworkManager.shared.debugRecordRunRoutingEvent(
                        runID: runID,
                        event: "context_builder.commit_outcome",
                        connectionID: cid,
                        fields: ["outcome": String(describing: result.outcome)]
                    )
                #endif
                guard result.outcome == .committed, let committedTab = result.committedTab else { return false }
                await noteCommittedTabSnapshotRetention(committedTab, on: record, retained: retainedReceipt)
                // A run that lost its tab while the commit finished keeps its receipt and
                // publishes nothing more into the tab's session.
                guard retainedReceipt, acceptsEvents(from: record) else { return false }
                record.session.usedAgentOutputAsPrompt = committedTab.usedAgentOutputAsPrompt
                return !record.hasDeferredCancellationPending && activeAgentRuns.contains(runID)
            },
            beforeTerminationRequest: {
                await record.reportProgress(.childConnectionTermination)
            },
            requestTermination: { [weak self] cid in
                guard let self, !drainOutcome.transportAlreadyClosed else { return Task {} }
                debugLog("commitTabContextForAgent: requesting termination for agent connection \(cid) runID=\(runID)")
                return Task {
                    await ServerNetworkManager.shared.terminateConnection(
                        cid,
                        reason: .runCompleted,
                        message: "context builder run completed successfully"
                    )
                }
            },
            beforeTerminationJoin: {
                await record.reportProgress(.childConnectionTerminationJoin)
            },
            cleanupMapping: { [weak self] cid in
                guard let self else { return }
                mcpServer.removeTabContext(
                    forConnectionID: cid,
                    clientName: agentClientName,
                    windowID: nil,
                    runID: runID
                )
            }
        )
        guard finalizedConnections else {
            if let contextCommitResult {
                return contextCommitResult
            }
            if !acceptsEvents(from: record) {
                return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                    outcome: .staleOrNoLongerCurrent,
                    committedTab: nil
                )
            }
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .failed("Context Builder response delivery did not finish for run \(runID.uuidString)."),
                committedTab: nil
            )
        }

        guard activeAgentRuns.remove(runID) != nil, acceptsEvents(from: record) else {
            return MCPServerViewModel.ContextBuilderTabContextCommitResult(
                outcome: .staleOrNoLongerCurrent,
                committedTab: nil
            )
        }
        if let clientName = agentClientName {
            mcpServer.removeTabContext(
                forConnectionID: nil,
                clientName: clientName,
                windowID: windowID,
                runID: runID
            )
        }
        return contextCommitResult ?? MCPServerViewModel.ContextBuilderTabContextCommitResult(
            outcome: .failed("Context Builder final context commit result is missing."),
            committedTab: nil
        )
    }

    /// Queues the run's frozen tab context for the next connection its policy admits.
    private func queueFrozenTabContext(for record: ContextBuilderRunRecord, clientName: String) {
        if let workspaceContext = record.workspaceContext {
            // The run configuration holds the prompt admitted for this call, refreshed after the
            // workspace context was frozen.
            let admittedContext = record.mcpConfiguration?.nestedTabContext ?? workspaceContext.frozenTabContext
            _ = mcpServer.installFrozenTabContext(
                clientID: nil,
                clientName: clientName,
                context: workspaceContext.nestedDiscoveryTabContext(
                    runID: record.runID,
                    promptText: admittedContext.promptText,
                    usedAgentOutputAsPrompt: admittedContext.usedAgentOutputAsPrompt
                )
            )
        } else if let configuration = record.mcpConfiguration {
            var nestedContext = configuration.nestedTabContext
            nestedContext.runID = record.runID
            nestedContext.frozenLookupContext = configuration.nestedTabContext.frozenLookupContext
            _ = mcpServer.installFrozenTabContext(
                clientID: nil,
                clientName: clientName,
                context: nestedContext
            )
        }
    }

    /// Arms the policy that admits the MCP helper of a process the run's provider is about to
    /// start after its first, and queues the run's frozen tab context for that connection: the
    /// helper of a new process shares neither the session token nor the binding of the one before
    /// it.
    ///
    /// Nothing is armed while the run's own policy is its only pending one and no connection has
    /// reserved it: that policy and the context queued with it serve whichever process connects
    /// first. A policy a connection has reserved or consumed admits no other, so from then on the
    /// new process starts only on a policy armed here. The policy table decides this, because a
    /// run is told it was routed only after its policy is consumed.
    private func armRelaunchAdmission(
        for record: ContextBuilderRunRecord,
        issuedBy admissions: ACPFollowUpRespawnAdmissions,
        spec: AgentRunSpec,
        policyTabID: UUID?,
        additionalTools: Set<String>?
    ) async -> HeadlessAgentRelaunchAdmission {
        guard let clientName = record.agentKind.mcpClientNameHint else { return .unavailable }
        let isCoveredByRunPolicy = await ServerNetworkManager.shared.hasSoleUnreservedPendingPolicy(
            for: clientName,
            runID: record.runID,
            windowID: spec.windowID
        )
        guard acceptsEvents(from: record) else { return .unavailable }
        guard !isCoveredByRunPolicy else { return .coveredByRunPolicy }
        let relaunchLease = try? AgentRunCoordinator.shared.makeLease(
            spec,
            tabID: policyTabID,
            additionalTools: additionalTools,
            reason: "discover-run-relaunch"
        )
        guard let relaunchLease,
              let admission = admissions.make(
                  agentKind: record.agentKind,
                  runID: record.runID,
                  makeLease: { _ in relaunchLease }
              )
        else { return .unavailable }
        // Arming suspends, and the run can be cancelled or lose its tab meanwhile. The context is
        // queued only for a policy that is armed for a run that still owns its tab, so a failure
        // here leaves nothing for a later connection to consume.
        guard await admission.arm(), !Task.isCancelled, acceptsEvents(from: record) else {
            await admission.settle(.failed)
            return .unavailable
        }
        queueFrozenTabContext(for: record, clientName: clientName)
        return .armed(admission)
    }

    private func clearTabContextForAgent(agent: AgentProviderKind, runID: UUID) async {
        mcpServer.discardDetachedContextBuilderTabContext(runID: runID)
        guard activeAgentRuns.remove(runID) != nil else {
            debugLog("clearTabContextForAgent: runID=\(runID) not tracked, skipping")
            return
        }
        debugLog("clearTabContextForAgent: runID=\(runID)")

        let windowID = mcpServer.windowID
        let agentClientName = agent.mcpClientNameHint

        // Find only agent-owned connections for this run (excludes host MCP connections)
        let agentConnections = await agentConnectionIDs(for: runID, agent: agent)

        for cid in agentConnections {
            debugLog("clearTabContextForAgent: terminating agent connection \(cid) runID=\(runID)")
            await ServerNetworkManager.shared.terminateConnection(
                cid,
                reason: .runCancelled,
                message: "context builder run cancelled/errored"
            )

            mcpServer.removeTabContext(
                forConnectionID: cid,
                clientName: agentClientName,
                windowID: nil,
                runID: runID
            )
        }

        // Run-level cleanup: ensure runID mappings & pending contexts are dropped
        if let clientName = agentClientName {
            mcpServer.removeTabContext(
                forConnectionID: nil,
                clientName: clientName,
                windowID: windowID,
                runID: runID
            )
        }
    }

    // MARK: - History

    private func saveRunToHistory(for session: TabSession) {
        let run = AgentRun(timestamp: Date(), log: session.agentLog, state: session.agentRunState)
        session.runHistory.insert(run, at: 0)
        if session.runHistory.count > maxHistoryCount {
            session.runHistory.removeLast(session.runHistory.count - maxHistoryCount)
        }
    }

    // MARK: - Agent message assembly

    private func buildAgentMessage(
        for session: TabSession,
        runID: UUID,
        workspaceContext: ContextBuilderWorkspaceContext?,
        mcpConfiguration: ContextBuilderMCPRunConfiguration? = nil,
        agentKind: AgentProviderKind? = nil
    ) async throws -> AgentMessage {
        guard let runBehavior = session.runStartBehavior else {
            throw ContextBuilderRunError.missingRunBehavior
        }
        let adjustedBudget = max(0, runBehavior.tokenBudget - 1500)
        let responseType = mcpConfiguration?.responseType
            ?? runBehavior.automaticFollowUp?.responseTypeString

        debugLog(
            "buildAgentMessage: isMCPControlledRun=\(session.isMCPControlledRun), "
                + "responseType=\(responseType ?? "nil"), tokenBudget=\(runBehavior.tokenBudget)"
        )

        let systemPrompt = SystemPromptService.discoverPrompt(
            tokenBudget: adjustedBudget,
            agentKind: agentKind ?? selectedAgent,
            enhancementMode: runBehavior.enhancementMode,
            allowClarifyingQuestions: runBehavior.allowClarifyingQuestions,
            responseType: responseType,
            instructions: session.runStartInstructions ?? "",
            questionTimeoutSeconds: runBehavior.questionTimeoutSeconds
        )
        debugLog("System prompt includes ask_user: \(systemPrompt.contains("ask_user"))")
        let userMessage = await buildAgentUserMessage(
            for: session,
            adjustedBudget: adjustedBudget,
            lookupContext: workspaceContext?.lookupContext
                ?? mcpConfiguration?.nestedTabContext.frozenLookupContext
        )
        return AgentMessage(systemPrompt: systemPrompt, userMessage: userMessage)
    }

    private func buildAgentUserMessage(
        for session: TabSession,
        adjustedBudget: Int,
        lookupContext: WorkspaceLookupContext?
    ) async -> String {
        // Context builder prompt IDs captured at run start (always set by captureRunStartState)
        let contextBuilderPromptIDs = session.runStartContextBuilderPromptIDs ?? []
        let instructions = session.runStartInstructions ?? ""

        // PRIORITY 1: Use run-start captured state (prevents tab bleed)
        if let promptText = session.runStartPromptText,
           let selection = session.runStartSelection
        {
            let fileTree = await buildFileTree(from: selection, lookupContext: lookupContext)
            debugLog("Using run-start captured state for tab=\(session.tabID)")
            return makeUserMessage(
                fileTree: fileTree,
                userPrompt: promptText,
                discoverInstructions: instructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        // PRIORITY 2: Workspace snapshot (fallback, may be slightly stale)
        if let snapshot = snapshotForTab(session.tabID) {
            let fileTree = await buildFileTree(from: snapshot.selection, lookupContext: lookupContext)
            debugLog("Using workspace snapshot for tab=\(session.tabID)")
            return makeUserMessage(
                fileTree: fileTree,
                userPrompt: snapshot.promptText,
                discoverInstructions: instructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        // PRIORITY 3: Live UI state ONLY if still on correct tab
        // If the tab is no longer active and we have no captured state, something went wrong.
        guard session.tabID == currentTabID else {
            debugLog("ERROR: Tab context unavailable - tab switched before state was captured")
            return makeUserMessage(
                fileTree: "",
                userPrompt: "[Error: Tab context was not available. Please try running Context Builder again.]",
                discoverInstructions: instructions,
                adjustedBudget: adjustedBudget,
                contextBuilderPromptIDs: contextBuilderPromptIDs
            )
        }

        debugLog("Using live UI state (tab still active) for tab=\(session.tabID)")
        workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        let liveSelection = snapshotForTab(session.tabID)?.selection ?? StoredSelection()
        let fileTree = await buildFileTree(from: liveSelection, lookupContext: lookupContext)
        return makeUserMessage(
            fileTree: fileTree,
            userPrompt: promptManager.promptText,
            discoverInstructions: instructions,
            adjustedBudget: adjustedBudget,
            contextBuilderPromptIDs: contextBuilderPromptIDs
        )
    }

    private func makeUserMessage(
        fileTree: String,
        userPrompt: String,
        discoverInstructions: String,
        adjustedBudget: Int,
        contextBuilderPromptIDs: Set<UUID> = []
    ) -> String {
        var message = ""

        if !fileTree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <file_map>
            \(fileTree)
            </file_map>

            """
        }

        // Always include current prompt content if not empty - the system prompt controls what the agent does with it
        // (augment mode: preserve verbatim, preserve mode: don't touch, fullRewrite mode: rewrite completely)
        if !userPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <current_prompt_content>
            \(userPrompt)
            </current_prompt_content>

            """
        }

        // Include context builder custom prompts (meta prompts) before user instructions
        if let metaPromptText = ContextBuilderPromptStorage.shared.promptText(for: contextBuilderPromptIDs) {
            message += """
            \(metaPromptText)

            """
            print(metaPromptText)
        }

        if !discoverInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message += """
            <discover_instructions>
            \(discoverInstructions)
            </discover_instructions>

            """
        }

        message += """
        <metadata>
        <token_budget>\(adjustedBudget)</token_budget>
        <token_budget_guidance>
        Make a best effort to ensure the complete prompt (including all selected files and context) fits within the prescribed token budget of \(adjustedBudget) tokens.

        Context Optimization Strategy:
        - For MCP modes (like the current context_builder mode), selected files are automatically compressed to show only their codemaps (API signatures) instead of full content, dramatically reducing token usage
        - Codemaps provide type definitions, function signatures, and structure without full implementation details
        - Additional codemaps may be automatically included for types referenced by selected files (in 'auto' mode)
        - Use the MCP tools to check current token counts and adjust selection as needed to stay within budget

        Prioritize including files most relevant to the user's task while staying within the token budget.
        For additional files that may not fit, but are important, mention them in the prompt, with a short description for what they contain that may be relevant to the task.
        </token_budget_guidance>
        <output_format>
        The final prompt should be written with clear formatting, isolating important concepts in xml tags, and making use of clean markdown where possible.
        Do not add any outer wrapping for the complete prompt, as it will already be wrapped in <user_instructions>.
        </output_format>
        </metadata>
        """

        return message
    }

    private func buildFileTree(
        from selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil
    ) async -> String {
        if let lookupContext {
            return await AgentProviderContextBuilder.initialFileTree(
                selection: selection,
                store: promptManager.workspaceFileContextStore,
                lookupContext: lookupContext
            )
        }

        let snapshot = await promptManager.workspaceFileContextStore.makeFileTreeSelectionSnapshot(
            selection: selection,
            request: WorkspaceFileTreeSnapshotRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: false,
                includeLegend: true,
                showCodeMapMarkers: true,
                rootScope: .allLoaded
            ),
            profile: .uiAssisted
        )
        debugLog("Generating file tree for \(snapshot.roots.count) roots")
        debugLog("Selected files count: \(snapshot.selectedFileIDs.count)")
        let tree = CodeMapExtractor.generateFileTree(using: snapshot)
        debugLog("File tree length: \(tree.count) characters")
        return tree
    }

    private func snapshotForTab(_ tabID: UUID) -> ComposeTabState? {
        workspaceManager?.composeTab(with: tabID)
    }

    /// Captures the tab's prompt and selection state at discovery run start.
    /// This prevents tab bleed when user switches tabs during a run.
    private func captureRunStartState(
        for session: TabSession,
        workspaceContext: ContextBuilderWorkspaceContext? = nil,
        mcpConfiguration: ContextBuilderMCPRunConfiguration? = nil,
        instructions: String? = nil
    ) {
        if instructions == nil {
            promptManager.storeTypedInstructions()
        }
        // A run without a configuration comes from the view, so it's in the shown tab.
        let settings = (mcpConfiguration?.identity ?? shownTab).flatMap { workspaceManager?.composeTab(for: $0) }?.contextBuilder
            ?? ContextBuilderTabConfig()
        session.runStartInstructions = instructions ?? settings.instructions
        if let mcpConfiguration {
            session.runStartBehavior = mcpConfiguration.runBehavior
        } else {
            session.runStartBehavior = ContextBuilderRunBehavior.ui(
                settings: settingsManager.contextBuilderBehaviorSettings(),
                selectedFollowUp: settings.followUpType
            )
        }

        if let workspaceContext {
            session.runStartContextBuilderPromptIDs = Set(workspaceContext.frozenTabContext.selectedContextBuilderPromptIDs)
            // The prompt is the one admitted for this call; selection stays with the frozen context.
            session.runStartPromptText = mcpConfiguration?.nestedTabContext.promptText
                ?? workspaceContext.frozenTabContext.promptText
            session.runStartSelection = workspaceContext.frozenTabContext.selection
            debugLog("Captured run-start state from frozen Context Builder workspace context for tab=\(session.tabID)")
            return
        }

        if let mcpConfiguration {
            let snapshot = mcpConfiguration.nestedTabContext
            session.runStartContextBuilderPromptIDs = Set(snapshot.selectedContextBuilderPromptIDs)
            session.runStartPromptText = snapshot.promptText
            session.runStartSelection = snapshot.selection
            debugLog("Captured run-start state from frozen MCP context for tab=\(session.tabID)")
            return
        }

        session.runStartContextBuilderPromptIDs = Set(settings.selectedContextBuilderPromptIDs)

        // First try: workspace snapshot (most reliable source)
        if session.tabID == currentTabID {
            workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        if let snapshot = workspaceManager?.composeTab(with: session.tabID) {
            session.runStartPromptText = snapshot.promptText
            session.runStartSelection = snapshot.selection
            debugLog("Captured run-start state from workspace snapshot for tab=\(session.tabID)")
            return
        }

        // Fallback: Only use live UI if this is still the active tab
        // (safe because we haven't yielded yet, so no tab switch could have occurred)
        guard session.tabID == currentTabID else {
            debugLog("WARNING: No snapshot and tab not active; run may have stale context")
            session.runStartPromptText = ""
            session.runStartSelection = StoredSelection()
            return
        }

        // Capture from live UI prompt text with an empty selection if no compose snapshot exists.
        session.runStartPromptText = promptManager.promptText
        session.runStartSelection = StoredSelection()
        debugLog("Captured run-start prompt from live UI for tab=\(session.tabID); compose selection snapshot unavailable")
    }

    /// Clears the captured run-start state after a run completes or is cancelled.
    private func clearRunStartState(for session: TabSession) {
        session.runStartPromptText = nil
        session.runStartSelection = nil
        session.runStartContextBuilderPromptIDs = nil
        session.runStartInstructions = nil
        session.runStartBehavior = nil
    }

    // MARK: - Error handling

    private func extractVerboseErrorMessage(from error: Error) -> String {
        if error is ContextBuilderMCPRoutingError {
            return error.localizedDescription
        }

        let errorMessage: String = if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                detail
            case let .apiError(source):
                if let nsError = source as NSError? {
                    nsError.localizedDescription
                } else {
                    "Agent CLI encountered an error"
                }
            case let .invalidResponse(detail):
                detail
            default:
                "Unexpected error: \(error)"
            }
        } else {
            error.localizedDescription
        }

        let lowerMessage = errorMessage.lowercased()
        // Don't add generic guidance if the error already contains specific guidance
        // (e.g., 404 errors already explain about settings/account access)
        let hasSpecificGuidance = lowerMessage.contains("login") ||
            lowerMessage.contains("authenticate") ||
            lowerMessage.contains("authentication") ||
            lowerMessage.contains("api key") ||
            lowerMessage.contains("404") ||
            lowerMessage.contains("not found") ||
            lowerMessage.contains("settings")
        if !hasSpecificGuidance {
            let guidance = "\n\nEnsure you are logged into the agent CLI and have not hit rate limits."
            return errorMessage + guidance
        }

        return errorMessage
    }

    /// `asFriendlyString()` ignores `LocalizedError.errorDescription` for these follow-up errors.
    private func backgroundPlanErrorMessage(from error: Error) -> String {
        (error as? ContextBuilderGenerationError)?.errorDescription
            ?? (error as? OracleContextBuilderCompletionError)?.errorDescription
            ?? (error as? ChatToolError)?.errorDescription
            ?? error.asFriendlyString()
    }

    /// Formats tool arguments JSON into a compact, readable summary for display.
    /// Shows key parameters like paths, patterns, queries in a concise format.
    private func formatToolArgsSummary(_ argsJSON: String?) -> String? {
        guard let json = argsJSON,
              let data = json.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        var parts: [String] = []

        // Handle line ranges for read_file (show as "file.swift:10-50")
        if let path = args["path"] as? String {
            var pathPart = (path as NSString).lastPathComponent
            if let startLine = args["start_line"] as? Int {
                if let limit = args["limit"] as? Int, limit > 0 {
                    let (endLine, overflow) = startLine.addingReportingOverflow(limit - 1)
                    pathPart += overflow ? ":\(startLine)" : ":\(startLine)-\(endLine)"
                } else {
                    pathPart += ":\(startLine)"
                }
            }
            parts.append(pathPart)
        }

        // Handle new_path for file moves
        if let newPath = args["new_path"] as? String {
            parts.append("→ " + (newPath as NSString).lastPathComponent)
        }

        // Primary operation/action keys
        let opKeys = ["op", "action", "mode", "response_type", "type", "scope"]
        for key in opKeys {
            if let value = args[key] as? String, !value.isEmpty {
                parts.append(value)
                break // Only show one operation type
            }
        }

        // Content/target keys (if no path already added)
        if !args.keys.contains("path") {
            let contentKeys = ["pattern", "paths", "query", "compare", "command", "workspace", "chat_name", "chat_id"]
            for key in contentKeys {
                if let value = args[key] {
                    let formatted = formatArgValue(value)
                    if !formatted.isEmpty {
                        parts.append(formatted)
                        break // Only show one content value
                    }
                }
            }
        }

        // Special case: show "rewrite" indicator for full file rewrites
        if args["rewrite"] != nil {
            parts.append("rewrite")
        }

        // Special case: show search preview for apply_edits
        if let search = args["search"] as? String, !search.isEmpty {
            let preview = search.count > 25 ? String(search.prefix(22)) + "..." : search
            let singleLine = preview.replacingOccurrences(of: "\n", with: "↵")
            parts.append("\"\(singleLine)\"")
        }

        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Formats a single argument value for display.
    private func formatArgValue(_ value: Any) -> String {
        switch value {
        case let str as String:
            // Truncate long strings and show just the filename for paths
            if str.contains("/") {
                return (str as NSString).lastPathComponent
            }
            return str.count > 40 ? String(str.prefix(37)) + "..." : str
        case let arr as [Any]:
            if let first = arr.first {
                let formatted = formatArgValue(first)
                return arr.count > 1 ? "\(formatted) +\(arr.count - 1)" : formatted
            }
            return ""
        case let num as NSNumber:
            return num.stringValue
        default:
            return ""
        }
    }

    private struct AgentLogMapping {
        let entry: AgentLogEntry
        let dedupeKey: String?
    }

    private func mapStreamResultToLogEntry(_ result: AIStreamResult) -> AgentLogMapping? {
        let entryType: AgentLogEntryType
        let message: String
        let dedupeKey: String?

        switch result.type {
        case "content", "final_content":
            return nil // Assistant output is aggregated by TabSession.
        case "event":
            let eventMessage = result.text ?? ""
            guard shouldDisplayCompactStatusMessage(eventMessage) else { return nil }
            entryType = .tool
            message = eventMessage
            dedupeKey = nil
        case "tool_call":
            entryType = .tool
            let toolName = result.toolName ?? "tool"
            if let argsSummary = formatToolArgsSummary(result.toolArgsJSON) {
                message = "\(toolName): \(argsSummary)"
            } else {
                message = toolName
            }
            dedupeKey = toolDedupeKey(for: result)
        case "tool_result":
            return nil // Skip tool results to avoid duplicate entries
        case "error":
            entryType = .error
            message = result.text ?? "Agent reported an error."
            dedupeKey = nil
        case "system":
            entryType = .system
            message = result.text ?? ""
            dedupeKey = nil
        case "status":
            let statusMessage = result.text ?? result.reasoning ?? ""
            guard shouldDisplayCompactStatusMessage(statusMessage) else { return nil }
            entryType = .system
            message = statusMessage
            dedupeKey = "status:\(normalizedLogKeyComponent(statusMessage))"
        case "message_stop":
            entryType = .system
            if let prompt = result.promptTokens, let completion = result.completionTokens {
                message = "Tokens used: \(prompt) input, \(completion) output"
            } else {
                message = "Agent completed"
            }
            dedupeKey = "message-stop"
        default:
            let fallbackMessage = result.text ?? result.reasoning ?? "Unknown event"
            guard shouldDisplayCompactStatusMessage(fallbackMessage) else { return nil }
            entryType = .system
            message = fallbackMessage
            dedupeKey = "status:\(result.type):\(normalizedLogKeyComponent(fallbackMessage))"
        }

        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMessage.isEmpty else { return nil }
        return AgentLogMapping(
            entry: AgentLogEntry(timestamp: Date(), type: entryType, message: trimmedMessage),
            dedupeKey: dedupeKey
        )
    }

    private func toolDedupeKey(for result: AIStreamResult) -> String? {
        guard let invocationID = result.toolInvocationID else {
            return nil
        }
        return "tool:\(invocationID.uuidString)"
    }

    private func normalizedLogKeyComponent(_ value: String, limit: Int = 240) -> String {
        let normalized = value
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if normalized.count <= limit {
            return normalized
        }
        return String(normalized.prefix(limit))
    }

    private func shouldDisplayCompactStatusMessage(_ rawMessage: String) -> Bool {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.count <= 120 else { return false }
        return !looksLikePathOrCodeStatus(message)
    }

    private func looksLikePathOrCodeStatus(_ message: String) -> Bool {
        let lower = message.lowercased()
        let genericNoise = ["tool", "tools", "other", "resource", "resources", "content", "chunk"]
        if genericNoise.contains(lower) {
            return true
        }

        if lower.hasPrefix("@@") || lower.hasPrefix("diff --") || lower.hasPrefix("{") || lower.hasPrefix("[") {
            return true
        }

        if lower.hasPrefix("+") || lower.hasPrefix("-") {
            return true
        }

        let codeMarkers = ["{", "}", ";", "=>", "function ", "class ", "import ", "const ", "let ", "var "]
        if codeMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        let sourceExtensions = [
            ".swift", ".ts", ".tsx", ".js", ".jsx", ".json", ".md", ".py", ".rb", ".go",
            ".rs", ".java", ".kt", ".c", ".h", ".cpp", ".hpp", ".m", ".mm", ".sh",
            ".yaml", ".yml", ".toml", ".xml", ".html", ".css"
        ]
        let tokens = message
            .split(whereSeparator: { $0.isWhitespace || ",;()[]{}<>\"'".contains($0) })
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
        if tokens.contains(where: { token in
            let lowerToken = token.lowercased()
            return token.contains("/") ||
                token.contains("\\") ||
                sourceExtensions.contains(where: { lowerToken.hasSuffix($0) })
        }) {
            return true
        }

        return false
    }

    // MARK: - Plan Generation from Discovery

    /// Returns the effective prompt text for a tab (considering overrides).
    /// Used by the view to send the prompt through normal chat flow.
    @MainActor
    func effectivePrompt(for tabID: UUID) -> String? {
        guard let tab = workspaceManager?.composeTab(with: tabID) else { return nil }
        let overrides = tab.contextOverrides
        let prompt = overrides.useOverridePrompt
            ? overrides.overridePromptText
            : tab.promptText
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Centralized logic to compute chat name from a tab's title.
    /// Used by both UI auto-plan and MCP plan/question flows.
    @MainActor
    func chatNameForTab(_ tabID: UUID) -> String {
        let tabName = workspaceManager?.composeTab(with: tabID)?.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let workspaceName = workspaceManager?.activeWorkspace?.name ?? "Workspace"
        let defaultName = "Plan – \(workspaceName)"
        return (tabName?.isEmpty == false) ? tabName! : defaultName
    }

    /// Starts the run-start-captured automatic analysis after successful discovery.
    private func maybeGenerateAutomaticFollowUp(
        _ followUp: ContextBuilderFollowUpType,
        for session: TabSession
    ) {
        guard session.agentRunState == .completed else {
            debugLog("Automatic analysis skipped: run not completed for tab=\(session.tabID)")
            return
        }
        guard !session.didUserCancelActiveContextBuilderRun, !session.isCancelling else {
            debugLog("Automatic analysis skipped: user cancellation detected for tab=\(session.tabID)")
            return
        }
        guard !session.isMCPControlledRun else {
            debugLog("Automatic analysis suppressed for MCP-controlled run tab=\(session.tabID)")
            return
        }
        guard let oracleVM = oracleViewModel else {
            debugLog("Automatic analysis: OracleViewModel not set; skipping for tab=\(session.tabID)")
            return
        }
        guard effectivePrompt(for: session.tabID) != nil else {
            debugLog("Automatic analysis: no effective prompt; skipping for tab=\(session.tabID)")
            return
        }

        let chatName = chatNameForTab(session.tabID)
        let mode = followUp.headlessMode

        debugLog("Automatic analysis: starting background generation for tab=\(session.tabID), mode=\(mode)")
        startBackgroundPlanGeneration(
            tabID: session.tabID,
            oracleViewModel: oracleVM,
            chatName: chatName,
            mode: mode
        )
    }

    /// Whether the user may start a follow-up for the tab by hand. While another operation claims
    /// the tab, the tab's follow-up state is that operation's to write. The follow-up a run
    /// starts for itself runs under the run's own claim and does not ask.
    @MainActor
    func admitsManualFollowUp(forTabID tabID: UUID) -> Bool {
        !tabsHeldAgainstNewRun.contains(tabID)
    }

    /// Auto, Generate and Regenerate replace only this tab’s follow-up.
    /// - Parameters:
    ///   - tabID: The tab to generate for
    ///   - oracleViewModel: The OracleViewModel to use for follow-up generation
    ///   - chatName: Name for the resulting chat session
    ///   - mode: The headless mode (plan/review/chat) - determines which system prompt and generation path to use
    @MainActor
    func startBackgroundPlanGeneration(
        tabID: UUID,
        oracleViewModel: OracleViewModel,
        chatName: String = "Plan",
        mode: HeadlessMode = .plan
    ) {
        // Session must exist - caller ensures tab is valid
        let session = session(for: tabID)
        guard let originWorkspaceID = workspaceID(containing: tabID) else {
            session.backgroundPlanError = ContextBuilderGenerationError.missingWorkspace.errorDescription
            updateRuntimeBindings(from: session)
            return
        }

        // Cancel any existing background plan task for THIS tab only
        session.backgroundPlanTask?.cancel()

        // This launch now owns the tab's follow-up state. A follow-up it replaces can still be
        // unwinding for an unbounded time; it no longer matches and leaves that state, the task
        // handle, and the operation token alone.
        let followUpID = UUID()
        session.currentFollowUpID = followUpID
        stopFollowUpQueries(in: session)
        let profile = settingsManager.effectiveAgentModelsProfile(workspaceID: originWorkspaceID)

        session.generatedAnswerRoute = nil
        session.isBackgroundPlanGenerating = true
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        clearPendingBackgroundPlanUIRefresh(for: tabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)

        session.backgroundPlanTask = Task { @MainActor [weak self] in
            guard let self, let session = sessions[tabID], session.currentFollowUpID == followUpID else { return }

            do {
                let reply = try await runUIFollowUp(
                    tabID: tabID,
                    originWorkspaceID: originWorkspaceID,
                    profile: profile,
                    oracleViewModel: oracleViewModel,
                    chatName: chatName,
                    mode: mode,
                    followUpID: followUpID
                )
                guard isPresentSession(session), session.currentFollowUpID == followUpID else { return }
                if reply.oracleGroup == nil {
                    session.isBackgroundPlanGenerating = false
                    if let response = reply.response, !response.isEmpty {
                        session.backgroundPlanResponseText = response
                    }
                    clearPendingBackgroundPlanUIRefresh(for: tabID)
                    applyPlanPreview(to: session)
                    updateRuntimeBindings(from: session)
                }
            } catch {
                guard isPresentSession(session), session.currentFollowUpID == followUpID else { return }
                // Treat both outer Task cancellation and stream CancellationError as "user cancelled".
                if Task.isCancelled || (error is CancellationError) {
                    session.backgroundPlanResponseText = nil
                    session.backgroundPlanReasoningText = nil
                    session.backgroundPlanError = nil
                } else {
                    session.backgroundPlanError = backgroundPlanErrorMessage(from: error)
                }
                session.isBackgroundPlanGenerating = false
                clearPendingBackgroundPlanUIRefresh(for: tabID)
                applyPlanPreview(to: session)
                updateRuntimeBindings(from: session)
            }

            // The tab's current follow-up has settled: a UI run's token that only this follow-up
            // still held is released here, so no other run is admitted between the two.
            session.currentFollowUpID = nil
            session.backgroundPlanTask = nil
            releaseUIOperationTokenAfterFollowUp(from: session)
        }
    }

    private func runUIFollowUp(
        tabID: UUID,
        originWorkspaceID: UUID,
        profile: AgentModelsSettingsProfile,
        oracleViewModel: OracleViewModel,
        chatName: String,
        mode: HeadlessMode,
        followUpID: UUID
    ) async throws -> ChatSendReply {
        #if DEBUG
            if let runner = runTestHooks?.runUIFollowUp {
                return try await runner(tabID, mode)
            }
        #endif
        return try await generatePlanFromDiscovery(
            tabID: tabID,
            originWorkspaceID: originWorkspaceID,
            profile: profile,
            oracleViewModel: oracleViewModel,
            chatName: chatName,
            mode: mode,
            followUpID: followUpID
        )
    }

    /// Cancel any in-progress background plan generation for a specific tab and reset to "ready to generate" state.
    /// - Parameter tabID: The tab to cancel. If nil, cancels for the current active tab.
    @MainActor
    func cancelBackgroundPlanGeneration(forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }

        // 1) Cancel the underlying follow-up stream in OracleViewModel
        stopFollowUpQueries(in: session)

        // 2) Cancel the wrapper task (so outer await stack unwinds)
        session.backgroundPlanTask?.cancel()
        session.backgroundPlanTask = nil

        // 3) Reset UI state on the tab
        session.isBackgroundPlanGenerating = false
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.generatedAnswerRoute = nil
        clearPendingBackgroundPlanUIRefresh(for: targetTabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    /// Clear background plan state for a specific tab (e.g., when starting a new discovery run).
    /// - Parameter tabID: The tab to clear. If nil, clears for the current active tab.
    @MainActor
    func clearBackgroundPlanState(forTabID tabID: UUID? = nil) {
        cancelBackgroundPlanGeneration(forTabID: tabID)
        // generatedAnswerRoute is cleared in cancelBackgroundPlanGeneration
    }

    /// Claims the tab for an MCP-controlled discovery run plus any follow-up generation. A
    /// refusal leaves the tab's current operation, state, and log untouched.
    @MainActor
    func beginMCPControlledRun(
        forTabID tabID: UUID,
        workspaceID: UUID? = nil,
        responseType: String?,
        planModelName: String?
    ) throws -> UUID {
        let token = UUID()
        switch claimOperationToken(
            token,
            origin: .mcp,
            forTabID: tabID,
            workspaceID: workspaceID ?? workspaceManager?.activeWorkspaceID
        ) {
        case .claimed:
            break
        case .windowClosing, .tabUnavailable:
            throw CancellationError()
        case .tabBusy, .tabBusyInAnotherWindow:
            throw Self.tabBusyError
        }
        let session = session(for: tabID)
        session.mcpRoster = nil
        session.mcpResponseType = responseType
        session.mcpPlanModel = planModelName
        updateRuntimeBindings(from: session)
        return token
    }

    /// Confirms the caller still owns the tab's MCP claim and the window is still open. The MCP
    /// tool handler calls this after every suspension, before its next mutation.
    @MainActor
    func requireMCPControlOwnership(forTabID tabID: UUID, controlToken: UUID) throws {
        guard !hasPreparedForWindowClose else { throw CancellationError() }
        guard let token = sessions[tabID]?.operationToken,
              token.id == controlToken,
              token.origin == .mcp
        else {
            throw NSError(
                domain: "DiscoverAgent",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Context Builder MCP control ownership changed."]
            )
        }
    }

    /// Runs an admitted MCP call as one piece of work and gives the tab's claim an action that
    /// cancels it for as long as the claim holds the tab. Before the call's run is registered and
    /// after that run has ended, the action is the only way a tab or window close reaches the
    /// call. While the run is active, cancelling the work also cancels the run through the run's
    /// cancellation handler, which does nothing more once the run's own cancellation has been
    /// requested. Releasing the claim in the call's cleanup removes the action.
    ///
    /// The work runs in a task of its own so that it can be cancelled without cancelling the
    /// request. That task inherits the request's task-local context, and the request's own
    /// cancellation is passed on to it. Cancelling signals the step the work is suspended in. A
    /// step that does not respond still runs until it returns, and only then does the work
    /// unwind and the call's cleanup scope, which is what releases the claim, run.
    @MainActor
    func performAdmittedMCPCall<Reply>(
        forTabID tabID: UUID,
        controlToken: UUID,
        _ call: @escaping @MainActor () async throws -> Reply
    ) async throws -> Reply {
        try requireMCPControlOwnership(forTabID: tabID, controlToken: controlToken)
        let outcome = MCPCallOutcome<Reply>()
        let work = Task { @MainActor in
            do {
                outcome.result = try await .success(call())
            } catch {
                outcome.result = .failure(error)
            }
        }
        sessions[tabID]?.preparationCancellation = TabSession.PreparationCancellation(tokenID: controlToken) {
            work.cancel()
        }
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard let result = outcome.result else { throw CancellationError() }
        // A cancelled call reports its cancellation whatever the step it was suspended in went on
        // to return, so a call cut off by a tab or window close never answers for that tab.
        if work.isCancelled {
            throw CancellationError()
        }
        let replyFailure = sessions[tabID]?.operationToken.flatMap { $0.id == controlToken ? $0.replyFailure : nil }
        switch result {
        case let .failure(error) where !(error is CancellationError):
            noteCallFailure(forTabID: tabID, controlToken: controlToken, message: error.localizedDescription)
        case .success:
            if let replyFailure {
                noteCallFailure(forTabID: tabID, controlToken: controlToken, message: replyFailure)
            }
        case .failure:
            break
        }
        return try result.get()
    }

    /// Asks the MCP call that claimed the tab with `controlToken` to stop its work.
    /// Does nothing unless that claim still holds the tab and installed the action: a claim that
    /// was released or replaced cannot stop its successor's work.
    @MainActor
    func cancelMCPPreparation(forTabID tabID: UUID, controlToken: UUID) {
        guard let session = sessions[tabID],
              session.operationToken?.id == controlToken,
              let action = session.preparationCancellation,
              action.tokenID == controlToken
        else { return }
        action.cancel()
    }

    /// Releases the tab's MCP claim when the caller still owns it, once execution has settled for
    /// the run the claim started. Execution settles when the run's task has ended, and the task
    /// ends by clearing the run's routing policy, so no child of that run can then be routed
    /// into the tab a successor is admitted to. Tab close, window close, and app termination also
    /// settle it when their grace expires with the task still running. Then only this wait ends;
    /// the task does not. The claim refuses a successor while the tab is closing, once the tab
    /// has been removed, and in a closing window. A tab restored after its close has finished can
    /// be claimed while that task is still running. The guarded view-model updates check the
    /// session and the claim they captured before publishing; those checks do not cover writes
    /// inside an Oracle operation already in progress.
    @MainActor
    func clearMCPControlledRun(forTabID tabID: UUID, controlToken: UUID) async {
        for record in runRegistry.retainedRecordsSnapshot() where record.origin == .mcp(controlToken: controlToken) {
            await record.awaitExecutionSettlement()
        }
        guard let session = sessions[tabID], releaseOperationToken(controlToken, from: session) else { return }
        session.mcpRoster = nil
        session.mcpResponseType = nil
        session.mcpPlanModel = nil
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func generatedPlanResponseText(for tabID: UUID? = nil) -> String? {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return nil }
        return session.backgroundPlanResponseText
    }

    /// Use the generated plan text as the main prompt.
    /// Sets the prompt text in PromptViewModel and clears the plan generation state.
    @MainActor
    func useGeneratedPlanAsPrompt() {
        guard let tabID = currentTabID,
              let session = sessions[tabID],
              let planText = session.backgroundPlanResponseText,
              !planText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }

        // Set the prompt text
        promptManager.promptText = planText

        // Clear plan state for this tab (keep generatedAnswerRoute for "View in Chat" if desired)
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.backgroundPlanError = nil
        clearPendingBackgroundPlanUIRefresh(for: tabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    func activeRunBehavior(for tabID: UUID?) -> ContextBuilderRunBehavior? {
        guard let tabID,
              let record = runRegistry.activeRecord(tabID: tabID),
              acceptsEvents(from: record)
        else {
            return nil
        }
        return record.session.runStartBehavior
    }

    /// Returns the plan status for a specific tab, centralizing the view's switch logic.
    @MainActor
    func planStatus(for tabID: UUID?) -> ContextBuilderPlanStatus {
        guard let id = tabID, let session = sessions[id] else { return .idle }
        if session.isBackgroundPlanGenerating {
            return .generating
        }
        if let error = session.backgroundPlanError {
            return .error(error)
        }
        if let route = session.generatedAnswerRoute {
            let preview = session.backgroundPlanResponsePreviewText ?? session.backgroundPlanResponseText
            return .ready(route: route, previewText: preview)
        }
        return .idle
    }

    /// Returns the current context-builder follow-up Oracle chat ID for a tab, when known.
    @MainActor
    func currentFollowUpOracleChatID(for tabID: UUID?) -> String? {
        if let id = tabID {
            return sessions[id]?.generatedAnswerRoute?.chatID
        }
        return generatedAnswerRoute?.chatID
    }

    // MARK: - MCP Plan/Question Generation

    private func promptMode(for mode: HeadlessMode) -> PromptViewModel.PlanActMode {
        switch mode {
        case .plan:
            .plan
        case .review:
            .review
        case .chat:
            .chat
        }
    }

    #if DEBUG
        var followUpTimingForTesting: ((UUID) async -> ContextBuilderFollowUpFinalizationConfiguration)?
    #endif

    private func waitForFollowUpFinalization(
        in oracleViewModel: OracleViewModel,
        queryID: UUID,
        sessionID: UUID,
        isOracleLane: Bool = false,
        partialResponse: @escaping ContextBuilderFollowUpFinalizationMonitor.PartialResponse,
        progressReporter: ContextBuilderMCPProgressReporter?,
        activityReporter: ContextBuilderMCPActivityReporter?
    ) async throws -> ContextBuilderFollowUpFinalizationResult {
        let (activityEvents, activityContinuation) = AsyncStream<OracleMessageLifecycleActivityEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        let observerID = oracleViewModel.addMessageLifecycleActivityObserver(for: queryID) { event in
            activityContinuation.yield(event)
        }
        defer {
            oracleViewModel.removeMessageLifecycleActivityObserver(for: queryID, observerID: observerID)
            activityContinuation.finish()
        }

        var configuration = ContextBuilderFollowUpFinalizationConfiguration.production
        #if DEBUG
            configuration = await followUpTimingForTesting?(queryID) ?? configuration
        #endif
        return try await ContextBuilderFollowUpFinalizationMonitor.wait(
            activityEvents: activityEvents,
            configuration: configuration,
            isOracleLane: isOracleLane,
            waitForFinalization: {
                try await oracleViewModel.waitForContextBuilderCompletion(queryID)
            },
            partialResponse: {
                // Cancellation has already finalized and processed the message by the time this
                // runs, so its content (control tags stripped) beats the raw progress buffer.
                oracleViewModel.finalizedAssistantContent(for: queryID, in: sessionID)
                    ?? partialResponse()
            },
            cancelStreaming: {
                // A replacement turn can become the session's active query between the monitor
                // choosing the timeout and this running; only the timed-out query may be stopped.
                await oracleViewModel.cancelStreaming(in: sessionID, ifActiveQueryIs: queryID)
            },
            reportPhase: { phase in
                await progressReporter?(phase)
            },
            reportActivity: { phase, message in
                if !isOracleLane || phase != .messageFinalization {
                    await activityReporter?(phase, message)
                }
            }
        )
    }

    @MainActor
    func settleFollowUpFinalization(
        _ finalizationResult: ContextBuilderFollowUpFinalizationResult,
        oracleViewModel: OracleViewModel,
        queryID: UUID,
        oracleSession: ChatSession,
        originWorkspaceID: UUID,
        modeName: String,
        session: TabSession,
        ownerStillOwns: @MainActor () -> Bool = { true },
        timeoutSessionSaver: (@MainActor (ChatSession) async throws -> URL)? = nil
    ) async throws -> ChatSendReply {
        let responseText: String
        let errors: [String]?
        switch finalizationResult {
        case let .completed(response):
            responseText = response
            errors = nil
        case let .timedOut(timeout):
            responseText = timeout.responseText
            errors = [timeout.errorMessage]
            try await oracleViewModel.persistContextBuilderTimeoutResponse(
                responseText,
                queryID: queryID,
                sessionID: oracleSession.id,
                saveSession: timeoutSessionSaver
            )
            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating,
                  session.followUpQueries[oracleSession.id] == queryID,
                  ownerStillOwns()
            else {
                throw CancellationError()
            }
            // What did arrive is kept as the answer below.
            noteReplyFailure(forTabID: session.tabID, controlToken: session.operationToken?.id, message: timeout.errorMessage)
        }

        let reply = ChatSendReply(
            chatId: oracleSession.id,
            shortId: oracleSession.shortID,
            mode: modeName,
            response: responseText,
            errors: errors
        )

        session.isBackgroundPlanGenerating = false
        session.followUpQueries.removeAll()
        let route = ContextBuilderGeneratedAnswerRoute(
            workspaceID: originWorkspaceID,
            tabID: session.tabID,
            chatID: reply.shortId
        )
        recordFinishedAnswer(route, in: session)
        if let response = reply.response, !response.isEmpty {
            session.backgroundPlanResponseText = response
        }
        clearPendingBackgroundPlanUIRefresh(for: session.tabID)
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
        workspaceManager?.setActiveChatSessionID(reply.chatId, forTabID: session.tabID)

        return reply
    }

    /// Points the session at its finished answer and records the answer in the store, which keeps it after the session
    /// clears its route for the next run.
    private func recordFinishedAnswer(_ route: ContextBuilderGeneratedAnswerRoute, in session: TabSession) {
        session.generatedAnswerRoute = route
        workspaceManager?.tabActivity.recordBuilderAnswer(route)
    }

    private func publishGroup(
        _ result: OracleGroupResult, membership: OracleGroupMembership,
        session: TabSession, workspaceID: UUID, mode: String
    ) -> ChatSendReply {
        let visible = result.oracleResults.first { $0.status == .completed } ?? result.primary
        session.followUpQueries.removeAll()
        session.isBackgroundPlanGenerating = false
        let route = ContextBuilderGeneratedAnswerRoute(workspaceID: workspaceID, tabID: session.tabID, chatID: visible.chatID)
        if visible.status == .completed {
            recordFinishedAnswer(route, in: session)
        } else {
            session.generatedAnswerRoute = route
        }
        session.backgroundPlanResponseText = visible.response
        session.backgroundPlanError = visible.error?.message
        if result.primary.status != .completed {
            session.backgroundPlanReasoningText = nil
        }
        clearPendingBackgroundPlanUIRefresh(for: session.tabID)
        applyPlanPreview(to: session)
        if visible.role == .additional, let preview = session.backgroundPlanResponsePreviewText {
            let name = AIModel.fromModelName(visible.modelID)?.displayName ?? visible.modelID
            session.backgroundPlanResponsePreviewText = "\(OracleRosterContract.displayLabel(laneIndex: visible.laneIndex)) (\(name))\n\(preview)"
        }
        updateRuntimeBindings(from: session)
        workspaceManager?.setActiveChatSessionID(
            membership.members[visible.laneIndex].chatID,
            for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: session.tabID)
        )

        return ChatSendReply(
            chatId: membership.members[0].chatID, shortId: result.primary.chatID, mode: mode,
            response: result.primary.response, errors: nil, oracleGroup: result
        )
    }

    /// Unified follow-up generator that always streams in a real chat session.
    /// Used by both MCP-triggered follow-ups and UI auto-generate follow-ups.
    ///
    /// An MCP follow-up passes `owner`: the session it captured and its ownership check, which
    /// guard the view-model updates in this function. A UI follow-up passes none: it takes the
    /// tab's session, and its `followUpID` is what scopes it.
    @MainActor
    private func runFollowUpOracleStream(
        for tabID: UUID,
        originWorkspaceID: UUID,
        oracleViewModel: OracleViewModel,
        mode: HeadlessMode,
        prompt: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        chatName: String,
        modelSelection: OracleViewModel.ModelSelectionResult,
        followUpID: UUID? = nil,
        owner: (session: TabSession, stillOwns: @MainActor () -> Bool)? = nil,
        gitScopeOverride: GitInclusion? = nil,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> ChatSendReply {
        guard let session = owner?.session ?? sessions[tabID] else { throw CancellationError() }
        let ownerStillOwns: @MainActor () -> Bool = { [weak self] in
            self?.isPresentSession(session) == true && (owner?.stillOwns() ?? true)
        }
        // Every write below is to state a replacement follow-up owns once it has launched, so a
        // replaced follow-up stops at its next step instead of resetting or publishing over it.
        // An MCP follow-up stops the same way once its owner has lost the session.
        func ownsFollowUpState() -> Bool {
            session.ownsFollowUpState(followUpID) && ownerStillOwns()
        }
        func checkFollowUpOwnership() throws {
            try Task.checkCancellation()
            guard ownsFollowUpState(), session.isBackgroundPlanGenerating else { throw CancellationError() }
        }
        func checkActive() throws {
            try checkFollowUpOwnership()
            guard workspaceManager?.activeWorkspaceID == originWorkspaceID else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard ownsFollowUpState() else { throw CancellationError() }

        // Set initial UI state
        session.generatedAnswerRoute = nil
        session.isBackgroundPlanGenerating = true
        session.backgroundPlanError = nil
        session.backgroundPlanResponseText = nil
        session.backgroundPlanReasoningText = nil
        session.followUpQueries.removeAll()
        updateRuntimeBindings(from: session)

        let modeName = mode.mcpModeName
        let promptMode = promptMode(for: mode)

        let isFocusedTab = (promptManager.activeComposeTabID == tabID)
        let activeSessionID = oracleViewModel.workspaceManager.activeChatSessionID(forTabID: tabID) ?? oracleViewModel.currentSessionID
        let isUserStreaming = oracleViewModel.isSessionStreaming(activeSessionID)
        let shouldActivate = isFocusedTab && !isUserStreaming

        let oracleCount: Int = switch modelSelection {
        case .single: 1
        case let .group(models): models.count
        }
        let prompt = ContextBuilderGroupedPrompt.prepare(mode: mode, prompt: prompt, oracleCount: oracleCount)
        var singleQuery: (chat: UUID, query: UUID)?
        do {
            await progressReporter?(.payloadPackaging)
            try checkActive()
            let aiMessage = try await promptManager.buildHeadlessAIMessage(
                from: HeadlessContextSnapshot(
                    tabID: tabID,
                    promptText: prompt,
                    selection: selection,
                    lookupContext: lookupContext,
                    reviewGitContext: reviewGitContext,
                    finalReviewAuthorization: finalReviewAuthorization
                ),
                mode: mode,
                gitScopeOverride: mode == .review ? gitScopeOverride : nil
            )

            try checkActive()
            await progressReporter?(.sessionCreationAndPersist)
            try checkActive()

            func send(
                _ chat: UUID, selected: OracleViewModel.SelectedModel, primary: Bool,
                started: OracleViewModel.OracleQueryStarted? = nil
            ) async throws -> (UUID, ContextBuilderFollowUpFinalizationResult) {
                try checkActive()
                // The user can start a turn while the message-send stage is being reported.
                guard oracleViewModel.sessions.contains(where: { $0.id == chat }),
                      !oracleViewModel.isSessionStreaming(chat),
                      oracleViewModel.messagesSnapshot(for: chat).isEmpty else { throw CancellationError() }
                if let info = selected.mcpControlInfo {
                    oracleViewModel.setMCPSessionUIState(.init(
                        modelInfo: info, overrideModelName: selected.model.displayName,
                        overrideChatPresetName: selected.chatPresetID.flatMap { ChatPresetManager.shared.preset(with: $0)?.name }
                    ), for: chat)
                } else {
                    oracleViewModel.clearMCPSessionUIState(for: chat)
                }

                var partial: String?
                guard let query = await oracleViewModel.sendMessage(
                    prompt,
                    sessionID: chat,
                    overrideModel: selected.model,
                    overrideChatPresetID: selected.chatPresetID,
                    overrideMode: promptMode,
                    gitInclusionOverride: mode == .review ? gitScopeOverride : nil,
                    selectionOverride: selection,
                    lookupContextOverride: lookupContext,
                    overrideAIMessage: aiMessage,
                    completionPolicy: .contextBuilderStrict,
                    isOracleLane: started != nil,
                    onProgress: { [weak self] text, reasoning in
                        partial = text.isEmpty ? nil : text
                        guard let self, primary, ownsFollowUpState(), session.isBackgroundPlanGenerating else { return }
                        session.backgroundPlanResponseText = text
                        session.backgroundPlanReasoningText = reasoning
                        applyPlanPreview(to: session)
                        requestBackgroundPlanUIRefresh(for: tabID)
                        onProgress?(text, reasoning)
                    }
                ) else {
                    throw ChatToolError.internalError("Failed to start follow-up stream")
                }

                if let started {
                    await started(query)
                } else {
                    singleQuery = (chat, query)
                }
                do {
                    try checkActive()
                    session.followUpQueries[chat] = query
                    if primary {
                        await progressReporter?(.activeQueryAcquisition)
                        try checkActive()
                        await progressReporter?(.streaming)
                        try checkActive()
                    }
                    let result = try await waitForFollowUpFinalization(
                        in: oracleViewModel, queryID: query, sessionID: chat,
                        isOracleLane: started != nil, partialResponse: { partial },
                        progressReporter: started == nil ? progressReporter : nil,
                        activityReporter: primary ? activityReporter : nil
                    )
                    return (query, result)
                } catch {
                    guard started != nil else { throw error }
                    if !Task.isCancelled {
                        await oracleViewModel.cancelStreaming(in: chat, ifActiveQueryIs: query)
                    }
                    let completionError = error as? OracleContextBuilderCompletionError
                    if error is OracleLaneFailure || completionError == .emptyProcessedContent || completionError == .toolRequestOnly {
                        throw error
                    }
                    throw OracleLaneFailure(
                        code: error is CancellationError ? .cancelled : .providerFailed,
                        message: error.localizedDescription, partialResponse: partial
                    )
                }
            }

            let selected: OracleViewModel.SelectedModel
            switch modelSelection {
            case let .single(model):
                selected = model
            case let .group(models):
                let group = await oracleViewModel.createOracleGroupChats(
                    modelRaws: models, name: chatName, tabID: tabID,
                    agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID,
                    activateInUI: shouldActivate
                )
                let primaryID = group.members[0].chatID
                if ownsFollowUpState(), session.isBackgroundPlanGenerating, !Task.isCancelled {
                    session.generatedAnswerRoute = oracleViewModel.sessions.first { $0.id == primaryID }.map {
                        .init(workspaceID: originWorkspaceID, tabID: tabID, chatID: $0.shortID)
                    }
                    noteAnswerStarted(in: session)
                    updateRuntimeBindings(from: session)
                    await progressReporter?(.messageSend)
                }
                let turn = try await oracleViewModel.runOracleGroup(membership: group, turnID: UUID()) { [self] member, started in
                    try checkActive()
                    let chat = member.chatID
                    guard oracleViewModel.sessions.contains(where: { $0.id == chat && $0.oracleGroup == group }),
                          oracleViewModel.messagesSnapshot(for: chat).isEmpty else { throw CancellationError() }
                    let resolution = PromptViewModel.mcpOraclePlanningModelResolution(
                        rawValue: member.modelRaw, isModelAvailable: promptManager.mcpOracleIsProviderConfigured
                    )
                    guard case let .configured(model) = resolution else {
                        let message = PromptViewModel.mcpOraclePlanningModelErrorMessage(for: resolution) ?? "Oracle lane model is not configured."
                        let id = await oracleViewModel.recordFailedTurn(in: chat, question: prompt, error: message, isOracleLane: true)
                        await started(id)
                        throw OracleLaneFailure(code: .modelUnavailable, message: message)
                    }
                    let preset = owner == nil ? nil : oracleViewModel.resolveChatPreset(for: modeName, from: nil)
                    let lane = OracleViewModel.SelectedModel(model: model, mcpControlInfo: preset?.name, chatPresetID: preset?.id)
                    do {
                        let (query, result) = try await send(chat, selected: lane, primary: chat == primaryID, started: started)
                        switch result {
                        case let .completed(answer):
                            return answer
                        case let .timedOut(timeout):
                            var message = timeout.errorMessage
                            do {
                                try await oracleViewModel.persistContextBuilderTimeoutResponse(
                                    timeout.responseText, queryID: query, sessionID: chat
                                )
                            } catch {
                                message += " \(error.localizedDescription)"
                            }
                            throw OracleLaneFailure(code: .timeout, message: message, partialResponse: timeout.partialText)
                        }
                    } catch OracleContextBuilderCompletionError.emptyProcessedContent {
                        return nil
                    }
                }
                let result = await oracleViewModel.settleOracleGroup(turn)
                // A workspace switch can prevent a save after streaming ends, but the caller still owns the answers.
                try checkFollowUpOwnership()
                guard !result.oracleResults.allSatisfy({ $0.status == .cancelled }) else { throw CancellationError() }
                await progressReporter?(.messageFinalization)
                try checkFollowUpOwnership()
                return publishGroup(result, membership: group, session: session, workspaceID: originWorkspaceID, mode: modeName)
            }

            let createdSession = try await oracleViewModel.createSession(
                named: chatName,
                tabID: tabID,
                activateInUI: shouldActivate,
                setActiveForTab: true,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                requireLiveBlank: true
            )
            try checkActive()
            oracleViewModel.pinSession(createdSession.id)
            defer { oracleViewModel.unpinSession(createdSession.id) }
            session.generatedAnswerRoute = ContextBuilderGeneratedAnswerRoute(
                workspaceID: originWorkspaceID,
                tabID: tabID,
                chatID: createdSession.shortID
            )
            noteAnswerStarted(in: session)
            updateRuntimeBindings(from: session)

            await progressReporter?(.messageSend)
            let (queryId, finalizationResult) = try await send(createdSession.id, selected: selected, primary: true)
            try Task.checkCancellation()
            guard session.isBackgroundPlanGenerating, ownsFollowUpState() else { throw CancellationError() }

            return try await settleFollowUpFinalization(
                finalizationResult,
                oracleViewModel: oracleViewModel,
                queryID: queryId,
                oracleSession: createdSession,
                originWorkspaceID: originWorkspaceID,
                modeName: modeName,
                session: session,
                ownerStillOwns: ownerStillOwns
            )
        } catch {
            if let singleQuery {
                await oracleViewModel.cancelStreaming(in: singleQuery.chat, ifActiveQueryIs: singleQuery.query)
            }

            // An MCP follow-up that has lost its session ends as cancelled, whatever it failed with.
            guard ownerStillOwns() else { throw CancellationError() }
            guard session.ownsFollowUpState(followUpID) else {
                throw error
            }
            if error is CancellationError {
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.generatedAnswerRoute = nil
                session.backgroundPlanError = nil
            } else {
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.backgroundPlanError = backgroundPlanErrorMessage(from: error)
            }
            session.isBackgroundPlanGenerating = false
            session.followUpQueries.removeAll()
            clearPendingBackgroundPlanUIRefresh(for: tabID)
            applyPlanPreview(to: session)
            updateRuntimeBindings(from: session)
            throw error
        }
    }

    /// Run plan or question generation for MCP context_builder.
    /// This method encapsulates all UI state management for MCP-triggered plan/question generation,
    /// including cancellation wiring, progress updates, and cleanup.
    ///
    /// - Parameters:
    ///   - tabID: The tab to generate for
    ///   - oracleViewModel: The OracleViewModel to use for follow-up generation
    ///   - mode: `.plan`, `.chat` (question), or `.review`
    ///   - prompt: The effective prompt text (already computed by caller)
    ///   - selection: The file selection (already computed by caller)
    /// - Returns: The chat reply with chat_id for follow-up
    @MainActor
    func runMCPPlanOrQuestion(
        for identity: WorkspaceSelectionIdentity,
        oracleViewModel: OracleViewModel,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        mode: HeadlessMode,
        prompt: String,
        selection: StoredSelection,
        lookupContext: WorkspaceLookupContext? = nil,
        reviewGitContext: FrozenPromptGitReviewContext,
        finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        gitScopeOverride: GitInclusion? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) async throws -> ChatSendReply {
        let tabID = identity.tabID
        #if DEBUG
            if let runner = runTestHooks?.runMCPFollowUp {
                return try await runner(mode, prompt, selection)
            }
        #endif

        guard let originWorkspaceID = workspaceID(containing: tabID) else {
            throw ContextBuilderGenerationError.missingWorkspace
        }

        // What this follow-up owns is fixed here, before its first suspension: the tab's session,
        // the claim that session holds (none, for a follow-up run outside a claim), and the
        // planning model chosen under it. During any later suspension the tab can close, and be
        // restored under the same ID with a different session or claim, so finding a session for
        // the tab afterwards establishes nothing. The guarded view-model updates below require
        // this session and claim to still be the tab's, and Context Builder not to have prepared
        // for window close. Those checks do not cover writes inside an Oracle operation already
        // in progress.
        guard !hasPreparedForWindowClose, let session = sessions[tabID] else {
            throw CancellationError()
        }
        let claimID = session.operationToken?.id
        let roster = session.mcpRoster ?? ContextBuilderOracleRoster(
            profile: settingsManager.effectiveAgentModelsProfile(workspaceID: identity.workspaceID)
        )
        let ownsSession: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return isPresentSession(session) && session.operationToken?.id == claimID
        }

        let modeName = mode.mcpModeName
        await progressReporter?(.modelResolution)
        func resolve() async throws -> OracleViewModel.ModelSelectionResult {
            #if DEBUG
                if let resolver = runTestHooks?.resolveMCPFollowUpModel {
                    let model = try await resolver(modeName)
                    return .single(.init(model: model.model, mcpControlInfo: model.mcpControlInfo, chatPresetID: model.chatPresetID))
                }
            #endif
            // Presets can change during discovery. Only an omitted choice uses the current presets.
            if let selection = roster.selection {
                return selection
            }
            return try await oracleViewModel.resolveMCPFollowUpModel(
                mode: modeName, primary: roster.primary ?? "", additional: roster.additional
            )
        }
        let modelSelection = try await resolve()
        try Task.checkCancellation()
        guard ownsSession() else { throw CancellationError() }

        if workspaceManager?.activeWorkspaceID != identity.workspaceID {
            try roster.validateWorkspace(isActive: false)
            let (primary, reduced) = try await oracleViewModel.headlessFollowUpModel(modelSelection, mode: modeName)
            try Task.checkCancellation()
            guard ownsSession() else { throw CancellationError() }
            session.generatedAnswerRoute = nil
            session.isBackgroundPlanGenerating = true
            session.backgroundPlanError = nil
            session.backgroundPlanResponseText = nil
            session.backgroundPlanReasoningText = nil
            // `runHeadless` makes the answer's chat itself, so the handover counts from its start.
            noteAnswerStarted(in: session)
            updateRuntimeBindings(from: session)
            do {
                var reply = try await oracleViewModel.runHeadless(
                    prompt: prompt,
                    modelParam: nil,
                    chatName: chatNameForTab(tabID),
                    tabID: tabID,
                    selection: selection,
                    mode: mode,
                    gitScopeOverride: gitScopeOverride,
                    reviewGitContext: reviewGitContext,
                    workspaceID: identity.workspaceID,
                    lookupContext: lookupContext,
                    resolvedModel: primary,
                    finalReviewAuthorization: finalReviewAuthorization,
                    agentModeSessionID: agentModeSessionID,
                    agentModeRunID: agentModeRunID,
                    completionPolicy: .contextBuilderStrict,
                    onProgress: { text, reasoning in
                        guard ownsSession(), session.isBackgroundPlanGenerating else { return }
                        session.backgroundPlanResponseText = text
                        session.backgroundPlanReasoningText = reasoning
                    }
                )
                try Task.checkCancellation()
                guard ownsSession() else { throw CancellationError() }
                session.isBackgroundPlanGenerating = false
                let route = ContextBuilderGeneratedAnswerRoute(
                    workspaceID: identity.workspaceID,
                    tabID: tabID,
                    chatID: reply.shortId
                )
                recordFinishedAnswer(route, in: session)
                // An answer that timed out comes back as a reply with its error and the text that did arrive.
                if let message = reply.errors?.first {
                    noteReplyFailure(forTabID: tabID, controlToken: session.operationToken?.id, message: message)
                }
                reply.reducedToPrimaryForInactiveWorkspace = reduced
                session.backgroundPlanResponseText = reply.response
                workspaceManager?.setActiveChatSessionID(reply.chatId, for: identity)
                updateRuntimeBindings(from: session)
                return reply
            } catch {
                guard ownsSession() else { throw CancellationError() }
                session.isBackgroundPlanGenerating = false
                session.backgroundPlanError = error is CancellationError ? nil : error.asFriendlyString()
                session.backgroundPlanResponseText = nil
                session.backgroundPlanReasoningText = nil
                session.generatedAnswerRoute = nil
                updateRuntimeBindings(from: session)
                throw error
            }
        }

        return try await runFollowUpOracleStream(
            for: tabID,
            originWorkspaceID: originWorkspaceID,
            oracleViewModel: oracleViewModel,
            mode: mode,
            prompt: prompt,
            selection: selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            finalReviewAuthorization: finalReviewAuthorization,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            chatName: chatNameForTab(tabID),
            modelSelection: modelSelection,
            owner: (session, ownsSession),
            gitScopeOverride: gitScopeOverride,
            progressReporter: progressReporter,
            activityReporter: activityReporter
        )
    }

    #if DEBUG
        @MainActor
        func runMCPPlanOrQuestion(
            for tabID: UUID,
            oracleViewModel: OracleViewModel,
            agentModeSessionID: UUID? = nil,
            agentModeRunID: UUID? = nil,
            mode: HeadlessMode,
            prompt: String,
            selection: StoredSelection,
            lookupContext: WorkspaceLookupContext? = nil,
            reviewGitContext: FrozenPromptGitReviewContext,
            finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
            gitScopeOverride: GitInclusion? = nil,
            progressReporter: ContextBuilderMCPProgressReporter? = nil,
            activityReporter: ContextBuilderMCPActivityReporter? = nil
        ) async throws -> ChatSendReply {
            guard let workspaceID = workspaceManager?.activeWorkspaceID else {
                throw ContextBuilderWorkspaceContextError.missingWorkspace
            }
            return try await runMCPPlanOrQuestion(
                for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID),
                oracleViewModel: oracleViewModel,
                agentModeSessionID: agentModeSessionID,
                agentModeRunID: agentModeRunID,
                mode: mode,
                prompt: prompt,
                selection: selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                finalReviewAuthorization: finalReviewAuthorization,
                gitScopeOverride: gitScopeOverride,
                progressReporter: progressReporter,
                activityReporter: activityReporter
            )
        }
    #endif

    // MARK: - MCP UI State Setters

    // These allow MCP to update UI progress without going through startBackgroundPlanGeneration

    @MainActor
    func setBackgroundPlanGenerating(_ generating: Bool, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID else { return }
        let session = session(for: targetTabID)
        session.isBackgroundPlanGenerating = generating
        if generating {
            session.backgroundPlanError = nil
            session.backgroundPlanResponseText = nil
            session.backgroundPlanReasoningText = nil
        }
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func setBackgroundPlanResponseText(_ text: String, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }
        session.backgroundPlanResponseText = text
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    @MainActor
    func setBackgroundPlanReasoningText(_ text: String?, forTabID tabID: UUID? = nil) {
        let targetTabID = tabID ?? currentTabID
        guard let targetTabID, let session = sessions[targetTabID] else { return }
        session.backgroundPlanReasoningText = text
        applyPlanPreview(to: session)
        updateRuntimeBindings(from: session)
    }

    /// Use the workspace profile from launch even if settings change while Review prepares the diff.
    @MainActor
    func generatePlanFromDiscovery(
        tabID: UUID,
        originWorkspaceID: UUID,
        profile: AgentModelsSettingsProfile,
        oracleViewModel: OracleViewModel,
        chatName: String? = nil,
        mode: HeadlessMode = .plan,
        followUpID: UUID,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async throws -> ChatSendReply {
        // Get the tab's current state after Context Builder completed
        guard let tab = workspaceManager?.composeTab(with: tabID) else {
            throw ContextBuilderGenerationError.missingTab
        }

        // Effective prompt: override if set, else tab's promptText
        let overrides = tab.contextOverrides
        let prompt = overrides.useOverridePrompt
            ? overrides.overridePromptText
            : tab.promptText

        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ContextBuilderGenerationError.emptyPrompt
        }

        let modelSelection = try await uiFollowUpSelection(profile, mode: mode, oracle: oracleViewModel)
        try Task.checkCancellation()
        guard sessions[tabID]?.currentFollowUpID == followUpID, !hasPreparedForWindowClose else { throw CancellationError() }
        let selection = tab.selection

        let defaultChatName = switch mode {
        case .plan: "Plan"
        case .review: "Review"
        case .chat: "Answer"
        }
        let reviewGitContext = mode == .review
            ? await promptManager.freezePromptGitReviewContext(tabID: tabID, base: "HEAD")
            : .automaticOnly()

        return try await runFollowUpOracleStream(
            for: tabID,
            originWorkspaceID: originWorkspaceID,
            oracleViewModel: oracleViewModel,
            mode: mode,
            prompt: prompt,
            selection: selection,
            reviewGitContext: reviewGitContext,
            chatName: chatName ?? defaultChatName,
            modelSelection: modelSelection,
            followUpID: followUpID,
            onProgress: onProgress
        )
    }

    private func uiFollowUpSelection(
        _ profile: AgentModelsSettingsProfile, mode: HeadlessMode, oracle: OracleViewModel
    ) async throws -> OracleViewModel.ModelSelectionResult {
        let primary = profile.planningModelRaw ?? ""
        let extra = profile.askedAdditionalOracleModelRaws
        if !extra.isEmpty, !primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try await oracle.selectModel(
                modelParam: nil, mode: mode.mcpModeName, allPresets: [], promptVM: promptManager,
                planningModelRawOverride: primary, additionalOracleModels: extra
            )
        }
        let resolution = PromptViewModel.mcpOraclePlanningModelResolution(
            rawValue: primary,
            isModelAvailable: promptManager.mcpOracleIsProviderConfigured(for:)
        )
        switch resolution {
        case let .configured(model):
            return .single(.init(model: model, mcpControlInfo: nil, chatPresetID: nil))
        case .unconfigured:
            throw ContextBuilderGenerationError.oracleModelUnavailable("Choose an Oracle for this follow-up.")
        case .invalid:
            throw ContextBuilderGenerationError.oracleModelUnavailable("Choose a valid Oracle for this follow-up.")
        case let .unavailable(unavailable):
            throw ContextBuilderGenerationError.oracleModelUnavailable(
                "\(unavailable.displayName) is unavailable. Check its connection or choose another Oracle."
            )
        }
    }

    // MARK: - Clarifying Questions

    private var questionTimeout: TimeInterval {
        questionTimeoutSeconds
    }

    /// Ask the user a clarifying question and wait for their response.
    /// Called by the ask_user tool implementation in MCPServerViewModel.
    ///
    /// Legacy single-question adapter retained for existing in-process callers during migration.
    @MainActor
    func askUserQuestion(
        tabID: UUID,
        question: String,
        options: [String]?,
        context: String?,
        multiSelect: Bool = false,
        timeout: TimeInterval? = nil
    ) async throws -> UserQuestionResponse {
        let questionID = "response"
        let interaction = AgentAskUserInteraction(
            title: "Question",
            context: context,
            timeoutSeconds: timeout ?? questionTimeout,
            questions: [
                AgentAskUserQuestion(
                    id: questionID,
                    question: question,
                    options: (options ?? []).map { AgentAskUserOption(label: $0) },
                    allowsMultiple: multiSelect,
                    allowsCustom: true
                )
            ]
        )
        let response = try await askUser(tabID: tabID, interaction: interaction, expectedRunID: nil)
        if response.timedOut {
            return .timeout(elapsedSeconds: response.elapsedSeconds)
        }
        if response.skipped {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        let answer = response.answersByQuestionID[questionID]
        if answer?.skipped == true {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        return .answered(answer?.answers.joined(separator: "\n") ?? "", elapsedSeconds: response.elapsedSeconds)
    }

    /// Ask the user one structured ask_user interaction and wait for their response.
    @MainActor
    func canPresentAskUserInteraction(tabID: UUID, runID: UUID) -> Bool {
        guard sessions[tabID] != nil,
              let record = runRegistry.activeRecord(tabID: tabID)
        else {
            return false
        }
        return record.runID == runID
    }

    func capturedQuestionTimeoutSeconds(tabID: UUID, runID: UUID) -> TimeInterval? {
        guard let record = runRegistry.activeRecord(tabID: tabID),
              record.runID == runID,
              acceptsEvents(from: record)
        else {
            return nil
        }
        return record.session.runStartBehavior?.questionTimeoutSeconds
    }

    func askUserInteraction(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        runID: UUID? = nil
    ) async throws -> AgentAskUserResponse {
        try await askUser(tabID: tabID, interaction: interaction, expectedRunID: runID)
    }

    /// Ask the user one structured ask_user interaction and wait for their response.
    @MainActor
    func askUser(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        expectedRunID: UUID? = nil
    ) async throws -> AgentAskUserResponse {
        guard let session = sessions[tabID],
              let record = runRegistry.activeRecord(tabID: tabID),
              expectedRunID == nil || record.runID == expectedRunID,
              acceptsEvents(from: record)
        else {
            throw CancellationError()
        }
        try interaction.validate()
        guard session.pendingAskUser == nil else {
            throw ContextBuilderGenerationError.askUserAlreadyPending
        }

        let pending = AgentAskUserPendingState(
            interaction: interaction,
            timeoutStartedAt: interaction.askedAt
        )
        session.pendingAskUser = pending
        session.pendingAskUserRunID = record.runID

        // Auto-focus the window and switch to the correct compose tab when question is pending.
        // Await to ensure tab switch completes and UI bindings are updated before continuing.
        let didFocusAndPublish = await focusWindowForQuestion(tabID: tabID)
        guard sessions[tabID] === session,
              session.pendingAskUser?.interaction.id == interaction.id,
              session.pendingAskUserRunID == record.runID,
              acceptsEvents(from: record)
        else {
            if session.pendingAskUserRunID == record.runID {
                session.pendingAskUser = nil
                session.pendingAskUserRunID = nil
            }
            throw CancellationError()
        }
        if !didFocusAndPublish {
            // Fallback: ensure pendingAskUser is published even when we cannot focus/switch.
            updateRuntimeBindings(from: session)
        }

        let logQuestion = interaction.questions.count == 1
            ? interaction.questions[0].question
            : "\(interaction.questions.count) questions"
        session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: .system,
                message: "🤔 Agent is asking: \(logQuestion)"
            )
        )
        updateAgentLogBinding(from: session)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    session.pendingAskUser = nil
                    session.pendingAskUserRunID = nil
                    updateRuntimeBindings(from: session)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                session.askUserContinuation = continuation
                schedulePendingAskUserTimeout(
                    for: session,
                    interactionID: interaction.id,
                    runID: record.runID,
                    timeoutSeconds: interaction.timeoutSeconds,
                    startedAt: interaction.askedAt
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAskUserInteraction(
                    tabID: tabID,
                    interactionID: interaction.id,
                    runID: record.runID
                )
            }
        }
    }

    func updateAskUserDraft(tabID: UUID, interactionID: UUID, questionID: String, draft: AgentAskUserDraft) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.contains(where: { $0.id == questionID }),
              pending.draftsByQuestionID[questionID] != draft else { return }
        pending.draftsByQuestionID[questionID] = draft
        session.pendingAskUser = pending
        updateRuntimeBindings(from: session)
    }

    func updateAskUserQuestionIndex(tabID: UUID, interactionID: UUID, index: Int) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.indices.contains(index),
              pending.currentQuestionIndex != index else { return }
        pending.currentQuestionIndex = index
        session.pendingAskUser = pending
        updateRuntimeBindings(from: session)
    }

    /// Reset the pending Context Builder ask_user timeout after visible card activity.
    func noteAskUserCardActivity(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let runID = session.pendingAskUserRunID,
              session.askUserContinuation != nil
        else { return }

        schedulePendingAskUserTimeout(
            for: session,
            interactionID: interactionID,
            runID: runID,
            timeoutSeconds: pending.interaction.timeoutSeconds,
            startedAt: Date()
        )
        updateRuntimeBindings(from: session)
    }

    private func schedulePendingAskUserTimeout(
        for session: TabSession,
        interactionID: UUID,
        runID: UUID,
        timeoutSeconds: TimeInterval,
        startedAt: Date
    ) {
        session.askUserTimeoutTask?.cancel()
        session.pendingAskUserTimeoutGeneration &+= 1
        let generation = session.pendingAskUserTimeoutGeneration
        if var pending = session.pendingAskUser, pending.interaction.id == interactionID {
            pending.timeoutStartedAt = startedAt
            session.pendingAskUser = pending
        }
        let sleepNanoseconds = UInt64(max(0, timeoutSeconds) * 1_000_000_000)

        session.askUserTimeoutTask = Task { @MainActor [weak self, weak session] in
            do {
                try await Task.sleep(nanoseconds: sleepNanoseconds)
            } catch {
                return
            }

            guard let self,
                  let session,
                  session.pendingAskUserTimeoutGeneration == generation,
                  session.pendingAskUserRunID == runID,
                  pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
                  let pending = session.pendingAskUser,
                  pending.interaction.id == interactionID,
                  let continuation = session.askUserContinuation
            else { return }

            invalidatePendingAskUserTimeout(for: session)
            session.pendingAskUser = nil
            session.pendingAskUserRunID = nil
            session.askUserContinuation = nil

            let elapsedSeconds = max(0, Int(Date().timeIntervalSince(pending.interaction.askedAt)))
            let response = pending.interaction.buildTimedOutResponse(
                drafts: pending.draftsByQuestionID,
                elapsedSeconds: elapsedSeconds
            )
            logAskUserResponse(response, in: session)
            updateRuntimeBindings(from: session)
            continuation.resume(returning: response)
        }
    }

    private func invalidatePendingAskUserTimeout(for session: TabSession) {
        session.pendingAskUserTimeoutGeneration &+= 1
        session.askUserTimeoutTask?.cancel()
        session.askUserTimeoutTask = nil
        if var pending = session.pendingAskUser {
            pending.timeoutStartedAt = nil
            session.pendingAskUser = pending
        }
    }

    @discardableResult
    func cancelAskUserInteraction(
        tabID: UUID,
        interactionID: UUID,
        runID: UUID
    ) -> Bool {
        guard let session = sessions[tabID],
              session.pendingAskUserRunID == runID,
              session.pendingAskUser?.interaction.id == interactionID,
              let continuation = session.askUserContinuation
        else { return false }
        invalidatePendingAskUserTimeout(for: session)
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        session.askUserContinuation = nil
        updateRuntimeBindings(from: session)
        continuation.resume(throwing: CancellationError())
        return true
    }

    func submitAskUserResponse(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID)
        else { return }
        do {
            try resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: false)
        } catch {
            debugLog("submitAskUserResponse failed: \(error.localizedDescription)")
        }
    }

    func submitAskUserResponse(tabID: UUID, interactionID: UUID, draftsByQuestionID: [String: AgentAskUserDraft]) throws {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              var pending = session.pendingAskUser,
              pending.interaction.id == interactionID
        else { return }
        pending.draftsByQuestionID = draftsByQuestionID
        session.pendingAskUser = pending
        try resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: false)
    }

    func skipAskUser(tabID: UUID, interactionID: UUID) {
        guard let session = sessions[tabID],
              pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID)
        else { return }
        try? resolveAskUserResponse(for: session, interactionID: interactionID, skipAll: true)
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func noteQuestionCardActivity(tabID: UUID, questionID: UUID) {
        noteAskUserCardActivity(tabID: tabID, interactionID: questionID)
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func submitQuestionResponse(tabID: UUID, interactionID: UUID, response: String) {
        guard let session = sessions[tabID],
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let question = pending.interaction.questions.first
        else {
            debugLog("submitQuestionResponse: no pending question for tab \(tabID)")
            return
        }
        var draft = AgentAskUserDraft(customResponse: response)
        if let matchedOption = question.optionLabels.first(where: { $0 == response }) {
            draft = AgentAskUserDraft(selectedOptionLabels: [matchedOption])
        }
        try? submitAskUserResponse(tabID: tabID, interactionID: interactionID, draftsByQuestionID: [question.id: draft])
    }

    /// Legacy single-question UI shim retained for tests and old call sites during migration.
    func skipQuestion(tabID: UUID, interactionID: UUID) {
        skipAskUser(tabID: tabID, interactionID: interactionID)
    }

    /// Get pending structured ask_user interaction for a specific tab (for UI to query).
    @MainActor
    func pendingAskUser(for tabID: UUID?) -> AgentAskUserPendingState? {
        guard let tabID, let session = sessions[tabID] else { return nil }
        return session.pendingAskUser
    }

    /// Legacy single-question snapshot shim retained for tests and old call sites during migration.
    @MainActor
    func pendingQuestion(for tabID: UUID?) -> DiscoveryQuestion? {
        pendingAskUser(for: tabID)?.legacyDiscoveryQuestion
    }

    /// Cancel any pending question for a session (internal helper).
    private func cancelPendingQuestion(for session: TabSession, expectedRunID: UUID? = nil) {
        if let expectedRunID, session.pendingAskUserRunID != expectedRunID {
            return
        }
        invalidatePendingAskUserTimeout(for: session)
        let continuation = session.askUserContinuation
        session.askUserContinuation = nil
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        updateRuntimeBindings(from: session)
        continuation?.resume(throwing: CancellationError())
    }

    /// Focus the window and reveal the appropriate question surface when a clarifying question is pending.
    private func focusWindowForQuestion(tabID: UUID) async -> Bool {
        let windowID = mcpServer.windowID
        guard let windowState = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == windowID }) else {
            debugLog("focusWindowForQuestion: no window found for windowID=\(windowID)")
            return false
        }

        let didReveal = await windowState.revealPendingInteraction(
            tabID: tabID,
            surface: .contextualQuestion
        )
        guard didReveal else { return false }

        if let session = sessions[tabID] {
            updateRuntimeBindings(from: session)
            return true
        }

        return false
    }

    private func resolveAskUserResponse(for session: TabSession, interactionID: UUID, skipAll: Bool) throws {
        guard pendingAskUserIsOwnedByActiveRun(session, interactionID: interactionID),
              let pending = session.pendingAskUser,
              pending.interaction.id == interactionID,
              let continuation = session.askUserContinuation
        else { return }

        let elapsedSeconds = max(0, Int(Date().timeIntervalSince(pending.interaction.askedAt)))
        let response = if skipAll {
            pending.interaction.buildSkippedResponse(elapsedSeconds: elapsedSeconds)
        } else {
            try pending.interaction.buildSubmittedResponse(
                drafts: pending.draftsByQuestionID,
                elapsedSeconds: elapsedSeconds
            )
        }

        invalidatePendingAskUserTimeout(for: session)
        session.pendingAskUser = nil
        session.pendingAskUserRunID = nil
        session.askUserContinuation = nil
        logAskUserResponse(response, in: session)
        updateRuntimeBindings(from: session)

        continuation.resume(returning: response)
    }

    private func pendingAskUserIsOwnedByActiveRun(_ session: TabSession, interactionID: UUID) -> Bool {
        guard let runID = session.pendingAskUserRunID,
              session.pendingAskUser?.interaction.id == interactionID,
              let record = runRegistry.activeRecord(tabID: session.tabID),
              record.runID == runID
        else { return false }
        return acceptsEvents(from: record)
    }

    private func logAskUserResponse(_ response: AgentAskUserResponse, in session: TabSession) {
        let message: String
        let type: AgentLogEntryType
        if response.timedOut {
            message = "⏱️ Question timed out after \(response.elapsedSeconds) seconds"
            type = .system
        } else if response.skipped {
            message = "⏭️ Question skipped by user"
            type = .system
        } else {
            let answered = response.answersByQuestionID
                .sorted { $0.key < $1.key }
                .flatMap(\.value.answers)
                .joined(separator: "; ")
            message = answered.isEmpty ? "💬 User submitted answers" : "💬 User response: \(answered)"
            type = .user
        }
        session.appendLogEntry(
            AgentLogEntry(
                timestamp: Date(),
                type: type,
                message: message
            )
        )
    }
}

// MARK: - Context Builder Plan Status

enum ContextBuilderPlanStatus: Equatable {
    case idle
    case generating
    case ready(route: ContextBuilderGeneratedAnswerRoute, previewText: String?)
    case error(String)

    static func == (lhs: ContextBuilderPlanStatus, rhs: ContextBuilderPlanStatus) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.generating, .generating):
            true
        case let (.ready(a, _), .ready(b, _)):
            a == b
        case let (.error(a), .error(b)):
            a == b
        default:
            false
        }
    }
}

// MARK: - Context Builder Generation Errors

enum ContextBuilderGenerationError: LocalizedError {
    case oracleModelUnavailable(String)
    case emptyPrompt
    case missingTab
    case missingWorkspace
    case askUserAlreadyPending

    var errorDescription: String? {
        switch self {
        case let .oracleModelUnavailable(message): message
        case .emptyPrompt: "Context Builder has no prompt to generate from."
        case .missingTab: "Unable to locate the Context Builder tab."
        case .missingWorkspace: "Unable to locate the Context Builder workspace."
        case .askUserAlreadyPending: "ask_user is already waiting for a response in this Context Builder session."
        }
    }
}
