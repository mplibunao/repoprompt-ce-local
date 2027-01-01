import Combine
import os
import SwiftUI

#if DEBUG
    private var oracleViewModelDebugLoggingEnabled = false
#endif

private func oracleViewModelDebugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
        guard oracleViewModelDebugLoggingEnabled else { return }
        print("[OracleViewModel] \(message())")
    #endif
}

/// MessageReaper - Gradually releases messages to prevent UI stalls
@MainActor
protocol MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer
}

private struct DefaultMessageReaperTimerFactory: MessageReaperTimerFactory {
    func makeRepeatingTimer(
        interval: TimeInterval,
        block: @escaping (Timer) -> Void
    ) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true, block: block)
    }
}

@MainActor
private final class MessageReaperState {
    private var bins: [[AIChatMessage]] = []
    private var timer: Timer?
    private var timerChunkSize = 0
    private let timerFactory: any MessageReaperTimerFactory

    /// Minimum tick interval to prevent busy-loop when interval=0.0 is passed
    private static let minTickInterval: TimeInterval = 1.0 / 60.0 // ~16ms

    init(timerFactory: any MessageReaperTimerFactory) {
        self.timerFactory = timerFactory
    }

    deinit {
        timer?.invalidate()
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        guard !source.isEmpty else { return }
        var old = [AIChatMessage]()
        swap(&old, &source) // O(1) – UI becomes responsive immediately
        bins.append(old)
        startTimerIfNeeded(chunkSize: chunkSize, interval: interval)
    }

    private func startTimerIfNeeded(chunkSize: Int, interval: TimeInterval) {
        guard timer == nil else { return }
        timerChunkSize = max(1, chunkSize)
        // Sanitize interval and enforce minimum to prevent busy-loop
        let sanitized = interval.isFinite ? interval : 0
        let tickInterval = max(Self.minTickInterval, max(0.0, sanitized))
        let newTimer = timerFactory.makeRepeatingTimer(interval: tickInterval) { [state = self] timer in
            MainActor.assumeIsolated {
                state.handleDrainTimer(timer)
            }
        }
        newTimer.tolerance = tickInterval * 0.2 // Reduce energy churn
        timer = newTimer
    }

    private func handleDrainTimer(_ timer: Timer) {
        guard !bins.isEmpty else {
            timer.invalidate()
            self.timer = nil
            return
        }

        var bucket = bins.removeLast()
        let n = min(timerChunkSize, bucket.count)

        // Proactively shrink heavy fields before deallocation
        for i in 0 ..< n {
            var message = bucket[i]
            message.makeLightweight()
            bucket[i] = message
        }

        // Keep deallocation bounded to a small slice per tick
        autoreleasepool {
            bucket.removeFirst(n)
        }

        if !bucket.isEmpty {
            bins.append(bucket)
        } else if bins.isEmpty {
            timer.invalidate()
            self.timer = nil
        }
    }
}

@MainActor
final class MessageReaper {
    private let state: MessageReaperState

    convenience init() {
        self.init(timerFactory: DefaultMessageReaperTimerFactory())
    }

    init(timerFactory: any MessageReaperTimerFactory) {
        state = MessageReaperState(timerFactory: timerFactory)
    }

    func drain(
        _ source: inout [AIChatMessage],
        chunkSize: Int = 64,
        interval: TimeInterval = 0.0
    ) {
        state.drain(&source, chunkSize: chunkSize, interval: interval)
    }
}

/// High-level modes a chat turn can operate in.
enum ChatMode: String, Codable {
    case chat
    case plan
    case review

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "plan": self = .plan
        case "review": self = .review
        case "chat", "edit": self = .chat
        default: self = .chat
        }
    }

    /// Human-readable description for logging / UI.
    var description: String {
        switch self {
        case .chat: "Standard conversation mode"
        case .plan: "High-level planning (read-only)"
        case .review: "Code review mode (diff-focused, no edits)"
        }
    }
}

// MARK: - Message Finalisation Hub

struct OracleMessageLifecycleActivityEvent: Equatable {
    enum Kind: String {
        case streamActivity = "stream_activity"
        case streamInactivityWatchdogFired = "stream_inactivity_watchdog_fired"
        case finalizationWatchdogArmed = "finalization_watchdog_armed"
        case finalizationWatchdogFired = "finalization_watchdog_fired"
        case finalizationWatchdogCancelled = "finalization_watchdog_cancelled"
        case providerStopObserved = "provider_stop_observed"
        case finalizationStarted = "finalization_started"
        case finalizationCompleted = "finalization_completed"
        case streamCancelled = "stream_cancelled"
        case streamFailed = "stream_failed"
    }

    let kind: Kind

    var resetsInactivityTimeout: Bool {
        switch kind {
        case .streamActivity,
             .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var entersFinalization: Bool {
        switch kind {
        case .streamInactivityWatchdogFired,
             .providerStopObserved,
             .finalizationStarted,
             .finalizationCompleted,
             .streamCancelled,
             .streamFailed:
            true
        case .streamActivity,
             .finalizationWatchdogArmed,
             .finalizationWatchdogFired,
             .finalizationWatchdogCancelled:
            false
        }
    }

    var message: String {
        switch kind {
        case .streamActivity:
            "Oracle stream activity observed"
        case .streamInactivityWatchdogFired:
            "Oracle stream inactivity watchdog fired"
        case .finalizationWatchdogArmed:
            "Oracle finalization watchdog armed"
        case .finalizationWatchdogFired:
            "Oracle finalization watchdog fired"
        case .finalizationWatchdogCancelled:
            "Oracle finalization watchdog cancelled"
        case .providerStopObserved:
            "Oracle provider stop observed"
        case .finalizationStarted:
            "Oracle message finalization started"
        case .finalizationCompleted:
            "Oracle message finalization completed"
        case .streamCancelled:
            "Oracle stream cancellation entered finalization"
        case .streamFailed:
            "Oracle stream failure entered finalization"
        }
    }
}

enum OracleResponseCompletionPolicy: Equatable {
    case interactive
    case contextBuilderStrict
}

enum OracleMessageFinalizationOutcome: Equatable {
    case providerCompleted
    case providerTerminatedIncomplete(reason: String)
    case toolRequestOnly
    case streamEndedWithoutProviderCompletion
    case interactiveWatchdog
    case cancelled
    case failed(message: String)
}

enum OracleContextBuilderCompletionError: LocalizedError, Equatable {
    case missingExactQuery
    case missingFinalizationOutcome
    case providerTerminatedIncomplete(reason: String)
    case streamEndedWithoutProviderCompletion
    case interactiveWatchdogFinalization
    case providerStreamFailed(message: String)
    case emptyProcessedContent
    case toolRequestOnly

    var errorDescription: String? {
        switch self {
        case .missingExactQuery:
            "The exact Context Builder query could not be found."
        case .missingFinalizationOutcome:
            "The Context Builder query finalized without a terminal outcome."
        case let .providerTerminatedIncomplete(reason):
            "The provider ended the response before successful completion (reason: \(reason))."
        case .streamEndedWithoutProviderCompletion:
            "The provider stream ended before reporting completion."
        case .interactiveWatchdogFinalization:
            "The Context Builder query was finalized by the interactive inactivity watchdog."
        case let .providerStreamFailed(message):
            message
        case .emptyProcessedContent:
            "The Context Builder query completed without a response."
        case .toolRequestOnly:
            "asked to run a tool instead of answering"
        }
    }
}

actor MessageFinalisationHub {
    private struct WaiterKey: Hashable {
        let messageID: UUID
        let waiterID: UUID
    }

    private var waiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var cancelledWaiters: Set<WaiterKey> = []
    private var completedOutcomes: [UUID: OracleMessageFinalizationOutcome] = [:]

    func register(
        _ id: UUID,
        waiterID: UUID,
        cont: CheckedContinuation<Void, Never>
    ) {
        let key = WaiterKey(messageID: id, waiterID: waiterID)
        if completedOutcomes[id] != nil || cancelledWaiters.remove(key) != nil {
            cont.resume()
            return
        }
        waiters[id, default: [:]][waiterID] = cont
    }

    func fulfil(_ id: UUID, outcome: OracleMessageFinalizationOutcome) {
        if completedOutcomes[id] == nil {
            completedOutcomes[id] = outcome
        }
        cancelledWaiters = Set(cancelledWaiters.filter { $0.messageID != id })
        guard let list = waiters.removeValue(forKey: id) else { return }
        for continuation in list.values {
            continuation.resume()
        }
    }

    /// Cancels only the requesting task's waiter. Message completion remains authoritative
    /// for every other current or future waiter.
    func cancel(_ id: UUID, waiterID: UUID) {
        guard completedOutcomes[id] == nil else { return }
        if let continuation = waiters[id]?.removeValue(forKey: waiterID) {
            if waiters[id]?.isEmpty == true {
                waiters.removeValue(forKey: id)
            }
            continuation.resume()
        } else {
            cancelledWaiters.insert(WaiterKey(messageID: id, waiterID: waiterID))
        }
    }

    func isCompleted(_ id: UUID) -> Bool {
        completedOutcomes[id] != nil
    }

    func outcome(for id: UUID) -> OracleMessageFinalizationOutcome? {
        completedOutcomes[id]
    }

    #if DEBUG
        func hasRegisteredWaiter(for id: UUID) -> Bool {
            waiters[id]?.isEmpty == false
        }
    #endif

    /// Clean up any orphaned waiters (safety mechanism)
    func cleanup() {
        let allWaiters = waiters.values.flatMap(\.values)
        waiters.removeAll()
        cancelledWaiters.removeAll()
        for continuation in allWaiters {
            continuation.resume()
        }
    }
}

private struct SessionRunState {
    var activeQueryId: UUID?
    var activeStreamId: ChatStreamID?
    var isStreaming: Bool {
        activeQueryId != nil && activeStreamId != nil
    }
}

enum ChatSessionScope: String, CaseIterable, Identifiable {
    case activeTabOnly
    case all
    case unassigned

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .activeTabOnly:
            "This Tab"
        case .all:
            "All"
        case .unassigned:
            "Unassigned"
        }
    }
}

@MainActor
class OracleViewModel: ObservableObject {
    /// Publishing the displayed copy would wake every transcript on each word.
    var messages: [AIChatMessage] = [] {
        didSet {
            if !isBatchLoadingMessages, !isSessionStreaming(currentSessionID) {
                historyChanges.send()
            }
        }
    }

    private let historyChanges = PassthroughSubject<Void, Never>()
    private let transcriptUpdates = PassthroughSubject<UUID, Never>()
    @Published private(set) var streamingSessions: Set<UUID> = []
    @Published private(set) var currentQueryId: UUID?

    /// Per-session stream state
    private var runStateBySession: [UUID: SessionRunState] = [:]

    /// A chat can still be listed while deletion waits for its provider or file.
    private var deletingSessionIDs: Set<UUID> = []

    /// Per-message routing
    private var sessionIDByMessageId: [UUID: UUID] = [:]

    /// Per-session messages
    private var messageStore: [UUID: [AIChatMessage]] = [:]

    /// Per-session sequence numbering
    private var nextSequenceIndexBySession: [UUID: Int] = [:]

    /// Maps AI message/query IDs to the underlying AIQueriesService stream IDs for targeted cancellation.
    private var streamIDsByQueryId: [UUID: ChatStreamID] = [:]

    /// Gradual message cleanup to prevent UI stalls
    private let messageReaper = MessageReaper()

    /// A subject for programmatic text updates
    let programmaticSetText = PassthroughSubject<String, Never>()

    /// An ephemeral dictionary to remember typed drafts across tab changes / onDisappear
    private var ephemeralDrafts: [UUID: String] = [:]

    /// For each tab, the last run that was told about an earlier Oracle chat.
    private var runsToldOfAnEarlierChat: [UUID: UUID] = [:]

    /// Add a flag to signal focusing the input field
    @Published var focusInputField: Bool = false

    // Additional published properties
    @Published var debugMode: Bool = false
    @Published var isNewChat: Bool = false
    @Published var inputText: String = ""
    // NEW: flag to mute costly token recalcs while we bulk-append messages
    private var isBatchLoadingMessages = false

    // NEW: Skip the *first* autosave that occurs right after a workspace
    //       switch creates its implicit "New Chat".
    private var skipAutosaveCurrentSessionOnce: Bool = false

    /// Guard against tab-change reentry while switching sessions.
    private var isSwitchingTabsForSession: Bool = false

    static var runningOracleGroupIDs: Set<UUID> = []
    var latestOracleTurnIDs: [UUID: UUID] = [:]
    /// An empty set means all lanes finished but the group is still saving.
    @Published var answeringOracleLanes: [UUID: Set<UUID>] = [:]
    private var oracleLaneQueryIDs: Set<UUID> = []
    private(set) var isStoppingForTermination = false

    // Sessions pinned in memory (e.g. MCP tool calls building a reply).
    /// Kept across a workspace switch, because every holder still releases its own pin afterwards.
    private var pinnedSessionRefCounts: [UUID: Int] = [:]
    private var recentDisplayedSessionIDs: [UUID] = []
    private let recentDisplayedSessionLimit = 2
    private var sessionSwitchGeneration: Int = 0
    private(set) var workspaceChatSessionLoadGeneration: UInt64 = 0
    private var workspaceChatSessionLoadTasks: [UUID: Task<Void, Never>] = [:]
    private let workspaceSwitchChatStubLoadConcurrency = 4

    /// Session management
    @Published var sessions: [ChatSession] = [] {
        didSet {
            refreshSessionLists()
        }
    }

    @Published var currentSessionID: UUID? {
        didSet {
            syncMCPGlobalsForCurrentSession()
        }
    }

    @Published private(set) var sessionSwitchInProgressID: UUID?
    @Published private(set) var activeTabSessions: [ChatSession] = []
    @Published var sessionScope: ChatSessionScope = .activeTabOnly {
        didSet {
            refreshVisibleSessions()
        }
    }

    @Published private(set) var visibleSessions: [ChatSession] = []

    struct MCPSessionUIState: Equatable {
        var modelInfo: String
        var overrideModelName: String?
        var overrideChatPresetName: String?
    }

    // MCP control state - ephemeral, per session, cleared after each AI response
    @Published var mcpModelInfo: String?
    @Published var mcpOverrideChatPresetName: String?
    @Published var mcpOverrideModelName: String?
    private var mcpUIStateBySession: [UUID: MCPSessionUIState] = [:]

    /// Token tracking for UI
    @Published private(set) var tokenDisplayText: String = ""
    // NEW: live estimate for the *next* user prompt
    @Published private(set) var upcomingInputTokenText: String = ""

    /// Tick counter to force UI refresh when reasoning content updates during streaming
    private(set) var reasoningUpdateTick: Int = 0

    @MainActor
    private func syncMCPGlobalsForCurrentSession() {
        guard let sessionID = currentSessionID else {
            mcpModelInfo = nil
            mcpOverrideChatPresetName = nil
            mcpOverrideModelName = nil
            return
        }
        let state = mcpUIStateBySession[sessionID]
        mcpModelInfo = state?.modelInfo
        mcpOverrideChatPresetName = state?.overrideChatPresetName
        mcpOverrideModelName = state?.overrideModelName
    }

    @MainActor
    func setMCPSessionUIState(_ state: MCPSessionUIState, for sessionID: UUID) {
        mcpUIStateBySession[sessionID] = state
        if sessionID == currentSessionID {
            syncMCPGlobalsForCurrentSession()
        }
    }

    @MainActor
    func clearMCPSessionUIState(for sessionID: UUID) {
        mcpUIStateBySession.removeValue(forKey: sessionID)
        if sessionID == currentSessionID {
            syncMCPGlobalsForCurrentSession()
        }
    }

    /// Estimate tokens for the conversation history that will actually be
    /// re-sent with the next prompt.  This follows the same compression rules
    /// used in `buildConversationEntries()`.
    private func estimateHistoryTokens() -> Int {
        guard let sessionID = currentSessionID else { return 0 }
        let entries = buildConversationEntries(for: sessionID)
        return entries.reduce(0) { partial, entry in
            partial + TokenCalculationService.estimateTokens(for: entry.content)
        }
    }

    @MainActor
    private func updateUpcomingInputTokenText() {
        // Cancel any previous run
        upcomingTokenEstimateTask?.cancel()

        // Quick snapshot
        let inputTextSnap = inputText
        let promptTextTokensSnap = TokenCalculationService.estimateTokens(for: promptViewModel.promptText)
        let duplicateFactorSnap = promptViewModel.duplicateUserInstructionsAtTop ? 2 : 1

        // Capture conversation entries on the MainActor so we avoid hops later
        let entriesSnap = currentSessionID.map { buildConversationEntries(for: $0) } ?? []

        let task = Task.detached { [weak self, entriesSnap] in
            guard let self else { return }

            // Use chat preset's configuration for accurate token count
            let basePromptTokensSnap = await promptViewModel.calculateTokensForChatContext()

            // History tokens (only the portion that will be re-sent)
            let historyTokens = entriesSnap.reduce(0) {
                $0 + TokenCalculationService.estimateTokens(for: $1.content)
            }

            // User input
            let inputTokens = TokenCalculationService.estimateTokens(for: inputTextSnap)

            // Base prompt minus duplicated user-instruction section(s)
            var basePrompt = basePromptTokensSnap
            basePrompt -= promptTextTokensSnap * duplicateFactorSnap
            basePrompt = max(basePrompt, 0)

            // Grand total
            let total = basePrompt + historyTokens + inputTokens

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display = "Next msg: ~\(fmt(total))k tokens"

            await MainActor.run {
                self.upcomingInputTokenText = display
                // done
                self.upcomingTokenEstimateTask = nil
            }
        }
        upcomingTokenEstimateTask = task
    }

    // NEW: keep references to background calculations so we can cancel them
    private var latestTokenCountsTask: Task<Void, Never>?
    private var upcomingTokenEstimateTask: Task<Void, Never>?
    private var autosaveTasksByWorkspaceID: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// Chats whose row can be newer than the file, each with an ID for the newest change. A save clears only its own ID, and a
    /// group's last save clears the ID that an earlier failed save left.
    private(set) var unsavedRows: [UUID: UUID] = [:]

    /// Store Combine cancellables
    private var cancellables = Set<AnyCancellable>()

    /// Token for tab-close listener (to remove on deinit if needed)
    private var tabCloseListenerToken: UUID?

    var currentSession: ChatSession? {
        guard let id = currentSessionID else { return nil }
        return sessions.first { $0.id == id }
    }

    @MainActor
    private func refreshSessionLists() {
        refreshActiveTabSessions()
        refreshVisibleSessions()
        refreshActiveChatTabs()
    }

    @MainActor
    private func refreshActiveTabSessions() {
        guard let tabID = promptViewModel.activeComposeTabID else {
            activeTabSessions = sessions
            return
        }
        activeTabSessions = sessions.filter { $0.composeTabID == tabID }
    }

    @MainActor
    private func refreshVisibleSessions() {
        switch sessionScope {
        case .activeTabOnly:
            visibleSessions = activeTabSessions
        case .all:
            visibleSessions = sessions
        case .unassigned:
            visibleSessions = sessions.filter { $0.composeTabID == nil }
        }
    }

    /// Copies the answering questions to the window's tab activity. A question starts when its placeholder was added.
    @MainActor
    private func refreshActiveChatTabs() {
        var questions: [WorkspaceSelectionIdentity: [UUID: Date]] = [:]
        for session in sessions where streamingSessions.contains(session.id) {
            guard let tabID = session.composeTabID,
                  let workspaceID = session.workspaceID ?? workspaceManager.activeWorkspaceID,
                  let queryID = runStateBySession[session.id]?.activeQueryId
            else { continue }
            let startedAt = messageStore[session.id]?.last { $0.id == queryID }?.timestamp ?? Date()
            questions[WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID), default: [:]][queryID] = startedAt
        }
        workspaceManager.tabActivity.setQuestions(questions)
    }

    /// Records a failed question in its chat's tab. A lane's failure is its group's to record.
    @MainActor
    func recordQuestionFailure(inChat chatID: UUID?, id: UUID, message: String) {
        guard let chat = sessions.first(where: { $0.id == chatID }),
              let tabID = chat.composeTabID,
              let workspaceID = chat.workspaceID ?? workspaceManager.activeWorkspaceID
        else { return }
        workspaceManager.recordTabActivityFailure(
            .oracle,
            in: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID),
            id: id,
            message: message,
            chatID: chat.shortID
        )
    }

    @MainActor
    func sessions(forTabID tabID: UUID?) -> [ChatSession] {
        guard let tabID else { return sessions }
        return sessions.filter { $0.composeTabID == tabID }
    }

    @MainActor
    func resolveExactSessionForPopover(
        chatID rawID: String,
        workspaceID: UUID,
        tabID: UUID
    ) async -> ChatSession? {
        let trimmedID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty,
              workspaceManager.activeWorkspaceID == workspaceID,
              let workspace = workspaceManager.activeWorkspace,
              workspace.id == workspaceID
        else { return nil }

        let targetUUID = UUID(uuidString: trimmedID)
        func matchesIdentity(_ session: ChatSession) -> Bool {
            if let targetUUID {
                return session.id == targetUUID
            }
            return session.shortID == trimmedID
        }
        func matchesRequestedTab(_ session: ChatSession) -> Bool {
            matchesIdentity(session)
                && session.workspaceID == workspaceID
                && session.composeTabID == tabID
        }
        let generation = workspaceChatSessionLoadGeneration
        func stillInScope() -> Bool {
            !Task.isCancelled && generation == workspaceChatSessionLoadGeneration
                && workspaceManager.activeWorkspaceID == workspaceID && workspaceManager.composeTab(with: tabID) != nil
        }
        func stableScopedSession(_ loaded: ChatSession) async -> ChatSession? {
            // An exact link can reach an entire group outside the history display limit.
            var headers: [ChatSession] = []
            if let group = loaded.validOracleGroup {
                for member in group.members where !sessions.contains(where: { $0.id == member.chatID }) {
                    if let header = try? await chatData.loadChatSession(id: member.chatID, for: workspace, stub: true),
                       header.sharesOracleGroup(with: loaded)
                    {
                        headers.append(header)
                    }
                }
            }
            guard stillInScope(),
                  let current = sessions.first(where: { $0.id == loaded.id && $0.fileURL == loaded.fileURL && matchesRequestedTab($0) }),
                  current.oracleGroup == loaded.oracleGroup, current.agentModeSessionID == loaded.agentModeSessionID,
                  current.agentModeRunID == loaded.agentModeRunID, !deletingSessionIDs.contains(current.id) else { return nil }
            for header in headers where !sessions.contains(where: { $0.id == header.id }) && oracleChatStillExists(header) {
                sessions.append(header)
            }
            return current
        }

        let initialIdentityMatches = sessions.filter(matchesIdentity)
        let initialScopedMatches = initialIdentityMatches.filter(matchesRequestedTab)
        guard initialScopedMatches.count <= 1 else { return nil }
        if targetUUID != nil, let inMemory = initialScopedMatches.first {
            guard initialIdentityMatches.count == 1,
                  let loaded = await ensureSessionLoadedForBackground(inMemory),
                  matchesRequestedTab(loaded)
            else { return nil }
            return await stableScopedSession(loaded)
        }
        if targetUUID != nil, !initialIdentityMatches.isEmpty {
            return nil
        }

        let persistedLookup: ChatSessionLookupResult
        do {
            persistedLookup = try await chatData.findSessionResult(
                for: workspace,
                id: trimmedID,
                composeTabID: tabID
            )
        } catch {
            return nil
        }
        guard stillInScope() else { return nil }
        let persisted: ChatSession?
        switch persistedLookup {
        case .notFound:
            persisted = nil
        case let .unique(session):
            persisted = session
        case .ambiguous:
            return nil
        }
        if let persisted, !matchesRequestedTab(persisted) {
            return nil
        }

        let refreshedIdentityMatches = sessions.filter(matchesIdentity)
        let refreshedScopedMatches = refreshedIdentityMatches.filter(matchesRequestedTab)
        guard refreshedScopedMatches.count <= 1 else { return nil }
        if let persisted,
           refreshedIdentityMatches.contains(where: { $0.id == persisted.id && !matchesRequestedTab($0) })
        {
            return nil
        }
        if let inMemory = refreshedScopedMatches.first {
            guard persisted.map({ $0.id == inMemory.id }) ?? true,
                  let loaded = await ensureSessionLoadedForBackground(inMemory),
                  matchesRequestedTab(loaded)
            else { return nil }
            return await stableScopedSession(loaded)
        }
        if targetUUID != nil, !refreshedIdentityMatches.isEmpty {
            return nil
        }
        guard let persisted, oracleChatStillExists(persisted), !sessions.contains(where: { $0.id == persisted.id }) else { return nil }
        refreshOracleChat(persisted)
        return await stableScopedSession(persisted)
    }

    var isAnySessionStreaming: Bool {
        !streamingSessions.isEmpty
    }

    @MainActor
    func isSessionStreaming(_ sessionID: UUID?) -> Bool {
        guard let sessionID else { return false }
        return streamingSessions.contains(sessionID)
    }

    func transcriptChanges(for sessionID: UUID?) -> AnyPublisher<UUID, Never> {
        transcriptUpdates.filter { $0 == sessionID }.eraseToAnyPublisher()
    }

    func oracleAnswerModel(_ messageID: UUID, in chat: ChatSession) -> String? {
        if let live = messageStore[chat.id] {
            return live.first { $0.id == messageID }?.modelName
        }
        return chat.messages.first { $0.id == messageID }?.modelName
    }

    @MainActor
    func messagesSnapshot(for sessionID: UUID?) -> [AIChatMessage] {
        guard let sessionID else { return messages }
        if let storedMessages = messageStore[sessionID] {
            return storedMessages
        }
        if currentSessionID == sessionID {
            return messages
        }
        return []
    }

    @MainActor
    @discardableResult
    func ensureSessionMessagesLoaded(_ sessionID: UUID) async -> Bool {
        guard let session = sessions.first(where: { $0.id == sessionID }) else { return false }
        return await ensureSessionLoadedForBackground(session) != nil
    }

    @MainActor
    func liveMessageCount(for sessionID: UUID?) -> Int? {
        guard let sessionID else { return nil }

        let persistedCount = sessions.first(where: { $0.id == sessionID })?.effectiveMessageCount

        if let storedMessages = messageStore[sessionID] {
            if !storedMessages.isEmpty {
                return storedMessages.count
            }
            if let persistedCount {
                return max(storedMessages.count, persistedCount)
            }
            if currentSessionID == sessionID {
                return messages.count
            }
            return storedMessages.count
        }

        if currentSessionID == sessionID {
            return messages.count
        }

        return persistedCount
    }

    @MainActor
    func activeQueryId(for sessionID: UUID) -> UUID? {
        runStateBySession[sessionID]?.activeQueryId
    }

    @MainActor
    private func recomputeWorkspaceBusyAndFontFreeze() {
        let anyStreaming = !streamingSessions.isEmpty
        workspaceManager.isChatBusy = anyStreaming
        refreshActiveChatTabs()

        if anyStreaming {
            FontScaleManager.shared.freeze()
        } else {
            FontScaleManager.shared.unfreeze()
        }
    }

    @MainActor
    private func ensureSessionStorage(_ sessionID: UUID) {
        if messageStore[sessionID] == nil {
            messageStore[sessionID] = []
        }
        if runStateBySession[sessionID] == nil {
            runStateBySession[sessionID] = SessionRunState()
        }
        if nextSequenceIndexBySession[sessionID] == nil {
            nextSequenceIndexBySession[sessionID] = 0
        }
    }

    @MainActor
    private func withSessionMessages(_ sessionID: UUID, _ mutate: (inout [AIChatMessage]) -> Void) {
        ensureSessionStorage(sessionID)
        var arr = messageStore[sessionID] ?? []
        let oldCount = arr.count
        mutate(&arr)
        // The pill needs to know when a chat gains or loses messages.
        if arr.count != oldCount {
            objectWillChange.send()
            // A save removes a message from the file only if this window removed it.
            let removedIDs = Set((messageStore[sessionID] ?? []).map(\.id)).subtracting(arr.map(\.id))
            sessions.first { $0.id == sessionID }?.fileRecord.markRemoved(removedIDs)
        }
        messageStore[sessionID] = arr
        if currentSessionID == sessionID {
            messages = arr
        }
        transcriptUpdates.send(sessionID)
    }

    @MainActor
    private func sessionNeedsMessageLoad(_ session: ChatSession) -> Bool {
        guard !session.isListStub, let storedMessages = messageStore[session.id] else { return true }
        return storedMessages.isEmpty && session.effectiveMessageCount > 0
    }

    /// Whether the chat is only listed. A turn started now would lose the messages in its file.
    /// A count of 0 can be out of date, so it doesn't make the chat a loaded one.
    func lacksSavedMessages(_ sessionID: UUID) -> Bool {
        messageStore[sessionID]?.isEmpty ?? true && sessions.first { $0.id == sessionID }?.isListStub == true
    }

    @MainActor
    private func setDisplayedSession(_ sessionID: UUID) {
        messages = messageStore[sessionID] ?? []
        currentQueryId = runStateBySession[sessionID]?.activeQueryId
        noteRecentlyDisplayedSession(sessionID)
    }

    @MainActor
    private func noteRecentlyDisplayedSession(_ sessionID: UUID) {
        recentDisplayedSessionIDs.removeAll { $0 == sessionID }
        recentDisplayedSessionIDs.insert(sessionID, at: 0)
        if recentDisplayedSessionIDs.count > recentDisplayedSessionLimit {
            recentDisplayedSessionIDs.removeSubrange(recentDisplayedSessionLimit...)
        }
    }

    // MARK: - Tab-Scoped Focus

    /// Focus a chat session that belongs to the given compose tab.
    /// Unlike `switchToSession`, this **never switches compose tabs** and
    /// silently returns if the session doesn't belong to `tabID`.
    /// Use from Oracle / Agent-mode UI that should stay on the current tab.
    @MainActor
    func focusSession(_ sessionID: UUID, forTab tabID: UUID, setActiveForTab: Bool = true) async {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              session.composeTabID == tabID else { return }
        // Reuse normal focus but suppress compose-tab switching via the
        // existing isSwitchingTabsForSession guard.
        let saved = isSwitchingTabsForSession
        isSwitchingTabsForSession = true
        defer { isSwitchingTabsForSession = saved }
        await switchToSession(sessionID, setActiveForTab: setActiveForTab)
    }

    @MainActor
    func pinSession(_ sessionID: UUID) {
        pinnedSessionRefCounts[sessionID, default: 0] += 1
    }

    @MainActor
    func unpinSession(_ sessionID: UUID, unload: Bool = true) {
        let newCount = (pinnedSessionRefCounts[sessionID] ?? 0) - 1
        if newCount <= 0 {
            pinnedSessionRefCounts.removeValue(forKey: sessionID)
        } else {
            pinnedSessionRefCounts[sessionID] = newCount
        }
        if unload {
            unloadNonCurrentSessions()
        }
    }

    @MainActor
    private func isSessionPinned(_ sessionID: UUID) -> Bool {
        (pinnedSessionRefCounts[sessionID] ?? 0) > 0
    }

    #if DEBUG
        @MainActor
        func isSessionPinnedForTesting(_ sessionID: UUID) -> Bool {
            isSessionPinned(sessionID)
        }
    #endif

    nonisolated static func shouldUseLivePromptStateForAutosave(
        sessionID: UUID,
        currentSessionID: UUID?,
        sessionComposeTabID: UUID?,
        activeComposeTabID: UUID?
    ) -> Bool {
        guard sessionID == currentSessionID else { return false }
        guard let sessionComposeTabID else { return true }
        guard let activeComposeTabID else { return false }
        return sessionComposeTabID == activeComposeTabID
    }

    @MainActor
    private func refreshSessionChatControlsFromLivePromptState(for sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].preferredAIModel = promptViewModel.preferredModel
        sessions[index].selectedChatPresetID = promptViewModel.selectedChatPresetID
    }

    @MainActor
    private func registerMessage(_ messageId: UUID, sessionID: UUID) {
        sessionIDByMessageId[messageId] = sessionID
    }

    @MainActor
    private func purgeSessionStorage(_ sessionID: UUID) {
        unsavedRows[sessionID] = nil
        let messageIDs: [UUID]
        if let stored = messageStore.removeValue(forKey: sessionID) {
            objectWillChange.send()
            transcriptUpdates.send(sessionID)
            messageIDs = stored.map(\.id)
        } else {
            messageIDs = sessionIDByMessageId.filter { $0.value == sessionID }.map(\.key)
        }
        for messageId in messageIDs {
            purgeMessageCaches(for: messageId)
        }
        recentDisplayedSessionIDs.removeAll { $0 == sessionID }
        runStateBySession.removeValue(forKey: sessionID)
        nextSequenceIndexBySession.removeValue(forKey: sessionID)
        clearMCPSessionUIState(for: sessionID)
    }

    @MainActor
    private func purgeMessageCaches(for messageId: UUID) {
        // Message-scoped cleanup only; does not cancel live streams or touch session-level state.
        sessionIDByMessageId.removeValue(forKey: messageId)
        streamIDsByQueryId.removeValue(forKey: messageId)
        cancelFinalizationWatchdog(for: messageId)
        clearStreamActivityTracking(for: messageId)
    }

    @MainActor
    private func clearAllSessionStorage() {
        sessionSwitchGeneration += 1
        unsavedRows.removeAll()
        let removedIDs = Array(messageStore.keys)
        messageStore.removeAll(keepingCapacity: false)
        for id in removedIDs {
            transcriptUpdates.send(id)
        }
        sessionIDByMessageId.removeAll(keepingCapacity: false)
        runStateBySession.removeAll(keepingCapacity: false)
        nextSequenceIndexBySession.removeAll(keepingCapacity: false)
        streamingSessions.removeAll()
        recentDisplayedSessionIDs.removeAll(keepingCapacity: false)
        mcpUIStateBySession.removeAll(keepingCapacity: false)
        sessionSwitchInProgressID = nil
        currentQueryId = nil
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func ownsActiveResponse(queryID: UUID, sessionID: UUID) -> Bool {
        runStateBySession[sessionID]?.activeQueryId == queryID && streamingSessions.contains(sessionID)
    }

    /// An empty Stop keeps the query ID for cleanup but removes the policy before publishing cancellation.
    private func canProduceResponse(queryID: UUID, sessionID: UUID) -> Bool {
        completionPolicies[queryID] != nil && ownsActiveResponse(queryID: queryID, sessionID: sessionID)
    }

    @MainActor
    private func setSessionStreaming(_ sessionID: UUID, queryId: UUID, streamId: ChatStreamID?) {
        ensureSessionStorage(sessionID)
        runStateBySession[sessionID]?.activeQueryId = queryId
        runStateBySession[sessionID]?.activeStreamId = streamId
        streamingSessions.insert(sessionID)

        if currentSessionID == sessionID {
            currentQueryId = queryId
        }
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func clearSessionStreaming(_ sessionID: UUID) {
        runStateBySession[sessionID]?.activeQueryId = nil
        runStateBySession[sessionID]?.activeStreamId = nil
        streamingSessions.remove(sessionID)

        if currentSessionID == sessionID {
            currentQueryId = nil
            // The final message was written while token estimates were suspended.
            historyChanges.send()
        }
        recomputeWorkspaceBusyAndFontFreeze()
    }

    @MainActor
    private func nextSequenceIndex(for sessionID: UUID) -> Int {
        let next = nextSequenceIndexBySession[sessionID, default: 0]
        nextSequenceIndexBySession[sessionID] = next + 1
        return next
    }

    let chatData: ChatDataService // Changed from private to let for MCP access
    let workspaceManager: WorkspaceManagerViewModel // Changed from private to let for MCP access

    private let finalisationHub = MessageFinalisationHub()

    // Dependencies
    let aiQueriesService: AIQueriesService
    let headlessRuntime: OracleHeadlessRuntime
    var promptViewModel: PromptViewModel

    #if DEBUG
        typealias OraclePostPackagingTransportOverride = @MainActor @Sendable (
            _ message: AIMessage,
            _ model: AIModel
        ) async throws -> (
            id: ChatStreamID,
            stream: AsyncThrowingStream<ChatStreamOutput, Error>
        )

        var oracleProfileForTesting: AgentModelsSettingsProfile?
        var oracleReviewPackagingTraceObserverForTesting:
            OracleReviewPackagingTraceContext.Observer?
        private var oraclePostPackagingTransportOverrideForTesting:
            OraclePostPackagingTransportOverride?

        func setOracleReviewPackagingTraceObserverForTesting(
            _ observer: OracleReviewPackagingTraceContext.Observer?
        ) {
            oracleReviewPackagingTraceObserverForTesting = observer
        }

        func setOraclePostPackagingTransportOverrideForTesting(
            _ override: OraclePostPackagingTransportOverride?
        ) {
            oraclePostPackagingTransportOverrideForTesting = override
        }

        enum OracleTurnCheckpoint {
            /// The prompt is ready and nothing has reached the provider. The turn waits here until
            /// the observer returns.
            case promptPackaged
            /// The turn's error handler or stream-end finalizer returned.
            case completionHandlerReturned
            case groupMemberLoaded
            /// A chat's file is gone and the chat is still listed. Reported with the session ID.
            case chatFileDeleted
            case providerStopReturned
            case emptyCancellationPublished
        }

        typealias OracleTurnObserver = @MainActor @Sendable (
            _ id: UUID,
            _ checkpoint: OracleTurnCheckpoint
        ) async -> Void

        private(set) var oracleTurnObserverForTesting: OracleTurnObserver?

        func setOracleTurnObserverForTesting(_ observer: OracleTurnObserver?) {
            oracleTurnObserverForTesting = observer
        }
    #endif

    /// Track the active retry task so it can be properly cancelled
    private var activeRetryTask: Task<Void, Error>?

    private var finalizationWatchdogs: [UUID: Task<Void, Never>] = [:]
    private var finalizationWatchdogTokens: [UUID: UUID] = [:]
    private var streamInactivityWatchdogs: [UUID: Task<Void, Never>] = [:]
    typealias MessageLifecycleActivityObserver = @MainActor @Sendable (
        _ event: OracleMessageLifecycleActivityEvent
    ) -> Void
    private var messageLifecycleActivityObservers: [UUID: [UUID: MessageLifecycleActivityObserver]] = [:]
    /// Prevents duplicate concurrent finalisers for the same assistant message.
    private var finalizingAIResponses: Set<UUID> = []
    private var lastAnyStreamActivityAt: [UUID: Date] = [:]
    private var lastTextStreamActivityAt: [UUID: Date] = [:]
    private var hasSeenNonReasoningText: Set<UUID> = []
    private var providerStopSeen: Set<UUID> = []
    private var completionPolicies: [UUID: OracleResponseCompletionPolicy] = [:]
    /// Tracks when we last armed the inactivity watchdog per query (for throttling)
    private var lastInactivityWatchdogArmAt: [UUID: Date] = [:]
    /// Minimum interval between watchdog re-arms during streaming (reduces Task churn)
    private let minWatchdogArmInterval: TimeInterval = 1.0
    private let preContentGrace: TimeInterval = 30.0
    static let postContentGrace: TimeInterval = 10.0
    private let finalizationSilenceGrace: TimeInterval = 4.0
    private let finalizationRetryDelay: TimeInterval = 1.5

    init(
        aiQueriesService: AIQueriesService,
        promptViewModel: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        chatData: ChatDataService
    ) {
        self.aiQueriesService = aiQueriesService
        headlessRuntime = OracleHeadlessRuntime(aiQueriesService: aiQueriesService)
        self.promptViewModel = promptViewModel
        self.workspaceManager = workspaceManager
        self.chatData = chatData
        debugMode = false

        // (removed old immediate $inputText sink)

        // Debounced input listener – cancels previous attempts automatically
        $inputText
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                updateUpcomingInputTokenText()
                self.promptViewModel.MarkDirty()
            }
            .store(in: &cancellables)

        // Refresh estimate when promptVM finishes heavy token recomputation
        promptViewModel.tokenCalculationCompletedPublisher
            .sink { [weak self] _ in
                self?.updateUpcomingInputTokenText()
            }
            .store(in: &cancellables)

        // Re-calculate estimate whenever chat history changes
        historyChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Skip updates during bulk-load or while streaming.
                if !isBatchLoadingMessages, !isSessionStreaming(currentSessionID) {
                    updateUpcomingInputTokenText()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self,
                      let windowID = notification.userInfo?["windowID"] as? Int,
                      windowID == self.promptViewModel.windowID else { return }
                let tabID = notification.userInfo?["tabID"] as? UUID
                Task { [weak self] in
                    await self?.handleActiveComposeTabChanged(tabID: tabID)
                }
            }
            .store(in: &cancellables)

        // Initial value
        updateUpcomingInputTokenText()

        /*
         self.workspaceManager.addBeforeSaveListener { [weak self] _ in
         	guard let self = self else { return }
         	self.autosaveChatHistory()
         }
         */

        // Setup workspace switch callback
        // New code using multi-listener approach:
        self.workspaceManager.addWorkspaceDidSwitchListener(label: "chat") { [weak self] newWS in
            guard let self else { return }
            let taskID = UUID()
            workspaceChatSessionLoadTasks[taskID] = Task { [weak self] in
                await self?.handleWorkspaceSwitched(to: newWS)
                self?.workspaceChatSessionLoadTasks.removeValue(forKey: taskID)
            }
        }

        // Register for tab-close events to cancel running streams before tabs are removed
        tabCloseListenerToken = promptViewModel.addComposeTabsWillCloseListener { [weak self] tabIDs in
            guard let self else { return }
            await handleComposeTabsWillClose(tabIDs)
        }
    }

    deinit {
        // Cancel all watchdog tasks
        for (_, task) in finalizationWatchdogs {
            task.cancel()
        }
        for (_, task) in streamInactivityWatchdogs {
            task.cancel()
        }
        for tasks in autosaveTasksByWorkspaceID.values {
            tasks.values.forEach { $0.cancel() }
        }

        // Cancel background token calculation tasks
        latestTokenCountsTask?.cancel()
        upcomingTokenEstimateTask?.cancel()

        // Cancel active retry task
        activeRetryTask?.cancel()

        // Cancel any active headless and chat streams
        let headlessRuntime = headlessRuntime
        let chatStreamIDs = Array(streamIDsByQueryId.values)
        let queriesService = aiQueriesService
        Task {
            await headlessRuntime.cancelAllStreams()
            for streamID in chatStreamIDs {
                await queriesService.cancelStream(id: streamID)
            }
        }
    }

    // MARK: - Finalization Watchdog (prevents 'stuck in progress' state)

    @MainActor
    func addMessageLifecycleActivityObserver(
        for queryId: UUID,
        observer: @escaping MessageLifecycleActivityObserver
    ) -> UUID {
        let observerID = UUID()
        messageLifecycleActivityObservers[queryId, default: [:]][observerID] = observer
        return observerID
    }

    @MainActor
    func removeMessageLifecycleActivityObserver(for queryId: UUID, observerID: UUID) {
        messageLifecycleActivityObservers[queryId]?.removeValue(forKey: observerID)
        if messageLifecycleActivityObservers[queryId]?.isEmpty == true {
            messageLifecycleActivityObservers.removeValue(forKey: queryId)
        }
    }

    static func lifecycleActivityKind(
        for output: ChatStreamOutput
    ) -> OracleMessageLifecycleActivityEvent.Kind? {
        if output.isTransportActivity || !output.text.isEmpty || !(output.reasoning?.isEmpty ?? true) {
            return .streamActivity
        }
        return nil
    }

    @MainActor
    func recordObservedStreamActivity(for queryId: UUID, at now: Date) {
        lastAnyStreamActivityAt[queryId] = now
        guard armStreamInactivityWatchdogThrottled(for: queryId, now: now) else { return }
        emitMessageLifecycleActivity(.streamActivity, for: queryId)
    }

    #if DEBUG
        @MainActor
        func lastObservedStreamActivityForTesting(for queryId: UUID) -> Date? {
            lastAnyStreamActivityAt[queryId]
        }

        @MainActor
        func hasSeenNonReasoningTextForTesting(for queryId: UUID) -> Bool {
            hasSeenNonReasoningText.contains(queryId)
        }

        @MainActor
        func hasStreamInactivityWatchdogForTesting(for queryId: UUID) -> Bool {
            streamInactivityWatchdogs[queryId] != nil
        }

        nonisolated func hasFinalisationWaiterForTesting(for queryId: UUID) async -> Bool {
            await finalisationHub.hasRegisteredWaiter(for: queryId)
        }
    #endif

    @MainActor
    private func emitMessageLifecycleActivity(
        _ kind: OracleMessageLifecycleActivityEvent.Kind,
        for queryId: UUID
    ) {
        let event = OracleMessageLifecycleActivityEvent(kind: kind)
        guard let observers = messageLifecycleActivityObservers[queryId] else { return }
        for observer in observers.values {
            observer(event)
        }
    }

    @MainActor
    private func currentInactivityGrace(for queryId: UUID) -> TimeInterval {
        let seenText = hasSeenNonReasoningText.contains(queryId)
        return seenText ? Self.postContentGrace : preContentGrace
    }

    @MainActor
    private func scheduleStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        guard completionPolicies[queryId] != .contextBuilderStrict else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }
        let grace = currentInactivityGrace(for: queryId)
        let task = Task { [weak self] in
            guard grace > 0 else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            } catch {
                return
            }
            guard let self else { return }
            await handleStreamInactivityTimeout(for: queryId)
        }
        streamInactivityWatchdogs[queryId] = task
    }

    @MainActor
    private func cancelStreamInactivityWatchdog(for queryId: UUID) {
        streamInactivityWatchdogs[queryId]?.cancel()
        streamInactivityWatchdogs[queryId] = nil
    }

    /// Throttled watchdog arm: only re-arms if enough time has passed since the last arm.
    /// This dramatically reduces Task allocations/cancellations during fast streaming.
    @MainActor
    @discardableResult
    private func armStreamInactivityWatchdogThrottled(
        for queryId: UUID,
        now: Date = Date()
    ) -> Bool {
        let lastArm = lastInactivityWatchdogArmAt[queryId] ?? .distantPast
        guard now.timeIntervalSince(lastArm) >= minWatchdogArmInterval else { return false }
        lastInactivityWatchdogArmAt[queryId] = now
        scheduleStreamInactivityWatchdog(for: queryId)
        return true
    }

    @MainActor
    private func clearStreamActivityTracking(for queryId: UUID) {
        cancelStreamInactivityWatchdog(for: queryId)
        lastAnyStreamActivityAt.removeValue(forKey: queryId)
        lastTextStreamActivityAt.removeValue(forKey: queryId)
        lastInactivityWatchdogArmAt.removeValue(forKey: queryId)
        hasSeenNonReasoningText.remove(queryId)
        providerStopSeen.remove(queryId)
    }

    @MainActor
    private func handleStreamInactivityTimeout(for queryId: UUID) async {
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId && !$0.isUser }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            streamInactivityWatchdogs[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            // Respect guarantee: never cancel before first non-reasoning token
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let lastHeartbeat = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastAnyActivity = lastHeartbeat else {
            // Missing activity timestamp – be conservative and re-arm
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        let now = Date()
        let grace = currentInactivityGrace(for: queryId)
        if !Self.shouldFireStreamInactivityWatchdog(
            lastActivityAt: lastAnyActivity,
            now: now,
            grace: grace
        ) {
            scheduleStreamInactivityWatchdog(for: queryId)
            return
        }

        emitMessageLifecycleActivity(.streamInactivityWatchdogFired, for: queryId)

        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)
        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    static func shouldFireStreamInactivityWatchdog(
        lastActivityAt: Date,
        now: Date,
        grace: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(lastActivityAt) > grace
    }

    @MainActor
    private func finalizationWatchdogDimensions(
        for queryId: UUID,
        status: String,
        outcome: String? = nil
    ) -> EditFlowPerf.Dimensions {
        EditFlowPerf.Dimensions(
            status: status,
            outcome: outcome,
            activeCount: finalizationWatchdogs.count
        )
    }

    @MainActor
    private func scheduleFinalizationWatchdog(for queryId: UUID, delay: TimeInterval = 1.5) {
        guard completionPolicies[queryId] != .contextBuilderStrict else { return }
        guard finalizationWatchdogs[queryId] == nil else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogSkip,
                finalizationWatchdogDimensions(for: queryId, status: "skipped_existing")
            )
            return
        }

        let token = UUID()
        finalizationWatchdogTokens[queryId] = token
        let task = Task { [weak self] in
            guard delay > 0 else {
                guard let self else { return }
                _ = completeFinalizationWatchdog(
                    for: queryId,
                    token: token,
                    status: "zero_delay",
                    shouldFire: false
                )
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self else { return }
            let shouldFire = completeFinalizationWatchdog(
                for: queryId,
                token: token,
                status: "fired",
                shouldFire: true
            )
            guard shouldFire else { return }
            await finalizationWatchdogFired(for: queryId)
        }
        finalizationWatchdogs[queryId] = task
        emitMessageLifecycleActivity(.finalizationWatchdogArmed, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogArm,
            finalizationWatchdogDimensions(for: queryId, status: "armed")
        )
    }

    @MainActor
    private func completeFinalizationWatchdog(
        for queryId: UUID,
        token: UUID,
        status: String,
        shouldFire: Bool
    ) -> Bool {
        guard finalizationWatchdogTokens[queryId] == token else {
            EditFlowPerf.event(
                EditFlowPerf.Stage.Finalization.watchdogComplete,
                finalizationWatchdogDimensions(for: queryId, status: "stale")
            )
            return false
        }
        finalizationWatchdogs[queryId] = nil
        finalizationWatchdogTokens[queryId] = nil
        if shouldFire {
            emitMessageLifecycleActivity(.finalizationWatchdogFired, for: queryId)
        }
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogComplete,
            finalizationWatchdogDimensions(for: queryId, status: status)
        )
        return shouldFire
    }

    @MainActor
    private func cancelFinalizationWatchdog(for queryId: UUID) {
        guard let task = finalizationWatchdogs.removeValue(forKey: queryId) else { return }
        task.cancel()
        finalizationWatchdogTokens[queryId] = nil
        emitMessageLifecycleActivity(.finalizationWatchdogCancelled, for: queryId)
        EditFlowPerf.event(
            EditFlowPerf.Stage.Finalization.watchdogCancel,
            finalizationWatchdogDimensions(for: queryId, status: "cancelled")
        )
    }

    @MainActor
    private func finalizationWatchdogFired(for queryId: UUID) async {
        // If already finished, nothing to do
        guard let sessionID = sessionIDByMessageId[queryId],
              isSessionStreaming(sessionID),
              let idx = messageStore[sessionID]?.firstIndex(where: { $0.id == queryId }),
              let message = messageStore[sessionID]?[idx],
              !message.isFinalized
        else {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if providerStopSeen.contains(queryId) {
            finalizationWatchdogs[queryId] = nil
            finalizationWatchdogTokens[queryId] = nil
            return
        }

        if !hasSeenNonReasoningText.contains(queryId) {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let lastActivityCandidate = lastAnyStreamActivityAt[queryId] ?? lastTextStreamActivityAt[queryId]
        guard let lastActivity = lastActivityCandidate else {
            scheduleFinalizationWatchdog(for: queryId, delay: finalizationSilenceGrace)
            return
        }

        let elapsed = Date().timeIntervalSince(lastActivity)
        if elapsed < finalizationSilenceGrace {
            let remaining = max(finalizationSilenceGrace - elapsed, finalizationRetryDelay)
            scheduleFinalizationWatchdog(for: queryId, delay: remaining)
            return
        }

        // Stream likely stuck. Cancel upstream and finalize with current content.
        // Targeted cancel for this specific stream
        if let streamId = streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            streamIDsByQueryId.removeValue(forKey: queryId)
        }
        let content = message.content

        // Clear the watchdogs to avoid double-finalization races
        cancelFinalizationWatchdog(for: queryId)
        clearStreamActivityTracking(for: queryId)

        Task {
            await self.finalizeAIResponse(
                aiResponseId: queryId,
                sessionID: sessionID,
                partialBuffer: content,
                outcome: .interactiveWatchdog
            )
        }
    }

    // MARK: - Message Finalisation

    @MainActor
    func persistContextBuilderTimeoutResponse(
        _ response: String,
        queryID: UUID,
        sessionID: UUID,
        saveSession: (@MainActor (ChatSession) async throws -> URL)? = nil
    ) async throws {
        guard let message = messageStore[sessionID]?.first(where: { $0.id == queryID && !$0.isUser }),
              let workspaceID = sessions.first(where: { $0.id == sessionID })?.workspaceID
        else {
            throw OracleContextBuilderCompletionError.missingExactQuery
        }

        guard message.isFinalized else {
            throw OracleContextBuilderCompletionError.missingFinalizationOutcome
        }

        withSessionMessages(sessionID) { messages in
            if let index = messages.firstIndex(where: { $0.id == queryID && !$0.isUser }) {
                messages[index].updateContent(response)
            }
        }

        await drainTrackedAutosaves(for: workspaceID)

        // Every suspension in this method can interleave with the user deleting or reordering
        // chats, or resending the turn, so the chat and the answer are re-resolved by id after
        // each one, never by a remembered position.
        guard let liveMessages = messageStore[sessionID],
              liveMessages.contains(where: { $0.id == queryID && !$0.isUser && $0.isFinalized }),
              let rowIndex = sessions.firstIndex(where: { $0.id == sessionID })
        else {
            throw OracleContextBuilderCompletionError.missingExactQuery
        }

        // The row gets the answer before the save. Otherwise a delete during the save would find the answer new and move the
        // chat's time.
        updateRow(at: rowIndex, with: liveMessages)
        guard let sessionIndex = try await saveRow(at: rowIndex, saveSession: saveSession) else {
            throw OracleContextBuilderCompletionError.missingExactQuery
        }
        // The save suspended as well. If a resend replaced the answer meanwhile, the file now
        // holds a stale transcript: refresh it from the current one and report the miss.
        guard let currentMessages = messageStore[sessionID],
              currentMessages.contains(where: { $0.id == queryID && !$0.isUser && $0.isFinalized })
        else {
            try await rewriteTranscriptAfterOwnershipMiss(sessionID: sessionID, saveSession: saveSession)
            throw OracleContextBuilderCompletionError.missingExactQuery
        }
        updateRow(at: sessionIndex, with: currentMessages)
        guard currentMessages.map(\.id) != liveMessages.map(\.id) else { return }

        // This save is awaited so that the file has what changed during the first save before settlement reports success.
        guard try await saveRow(at: sessionIndex, saveSession: saveSession) != nil else {
            throw OracleContextBuilderCompletionError.missingExactQuery
        }
        guard let settledMessages = messageStore[sessionID],
              settledMessages.contains(where: { $0.id == queryID && !$0.isUser && $0.isFinalized })
        else {
            try await rewriteTranscriptAfterOwnershipMiss(sessionID: sessionID, saveSession: saveSession)
            throw OracleContextBuilderCompletionError.missingExactQuery
        }
        // The row is left to the background save, which has to see a further turn as new to move the chat's time.
        if settledMessages.map(\.id) != currentMessages.map(\.id) {
            autosaveChatHistory(for: sessionID, force: true)
        }
    }

    /// The save that just returned wrote the transcript as it stood when the save began, so a
    /// chat that still exists is rewritten from the live store and that write is awaited before
    /// the miss is reported: a scheduled autosave can be lost to a quit or a failed write and
    /// leave the removed answer on disk.
    func rewriteTranscriptAfterOwnershipMiss(
        sessionID: UUID,
        saveSession: (@MainActor (ChatSession) async throws -> URL)?
    ) async throws {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              let liveMessages = messageStore[sessionID]
        else { return }
        updateRow(at: index, with: liveMessages)
        try await saveRow(at: index, saveSession: saveSession)
    }

    /// Gives the row the live messages. If that changes the row, it's ahead of its file, and leaving the chat has to save it
    /// if no other save succeeds. A change that the row already has keeps the mark of its own save.
    ///
    /// As in an ordinary save, a new or changed message moves the chat's time, and a removal alone doesn't. `removeMessage`
    /// has already saved the row by now. `editAndResendMessage` takes the old question out of the live chat without a save, and
    /// can then wait for a running answer to stop before it adds the new one.
    private func updateRow(at index: Int, with liveMessages: [AIChatMessage]) {
        let messages = Self.storedMessages(from: liveMessages)
        let rowMessages = Self.savedForm(of: sessions[index])
        guard messages != rowMessages else { return }
        if messages.movesChat(from: rowMessages) {
            sessions[index].savedAt = Date()
        }
        sessions[index].messages = messages
        unsavedRows[sessions[index].id] = UUID()
    }

    /// Saves the chat's row, waits for it and returns the row's place, or `nil` if the chat is gone. The row counts as ahead of
    /// its file until then, and afterwards too if the save fails or something else has changed the row meanwhile.
    @discardableResult
    private func saveRow(at index: Int, saveSession: (@MainActor (ChatSession) async throws -> URL)?) async throws -> Int? {
        let snapshot = sessions[index]
        let saveID = UUID()
        unsavedRows[snapshot.id] = saveID
        let fileURL: URL = if let saveSession {
            try await saveSession(snapshot)
        } else {
            try await autosaveSession(snapshot)
        }
        guard let saved = savedSessionIndex(snapshot, url: fileURL) else { return nil }
        sessions[saved].fileURL = fileURL
        clearUnsavedMark(saveID, of: snapshot.id)
        return saved
    }

    /// Clears the chat's mark in `unsavedRows` if it's still `mark`. A later change has its own mark, which has to stay.
    func clearUnsavedMark(_ mark: UUID?, of chatID: UUID) {
        if unsavedRows[chatID] == mark {
            unsavedRows[chatID] = nil
        }
    }

    /// The row's messages as a save writes them. A file can hold an empty list of paths where a save writes none.
    private static func savedForm(of row: ChatSession) -> [StoredMessage] {
        storedMessages(from: row.messages.map(parseSingleRawMessage))
    }

    static func storedMessages(from messages: [AIChatMessage]) -> [StoredMessage] {
        messages.map { message in
            StoredMessage(
                id: message.id,
                isUser: message.isUser,
                rawText: message.content,
                timestamp: message.timestamp,
                sequenceIndex: message.sequenceIndex,
                allowedFilePaths: message.allowedFilePaths.isEmpty ? nil : message.allowedFilePaths,
                promptTokens: message.promptTokens,
                completionTokens: message.completionTokens,
                cost: message.cost,
                modelName: message.modelName
            )
        }
    }

    /// The assistant content for `queryID` after finalization has processed it (control tags
    /// stripped), or `nil` while the message is still streaming or no longer belongs to the chat.
    @MainActor
    func finalizedAssistantContent(for queryID: UUID, in sessionID: UUID) -> String? {
        guard let message = messageStore[sessionID]?.first(where: { $0.id == queryID && !$0.isUser }),
              message.isFinalized
        else {
            return nil
        }
        return message.content
    }

    nonisolated func waitForContextBuilderCompletion(_ id: UUID) async throws -> String {
        if await finalisationHub.outcome(for: id) == nil {
            let hasExactMessage = await MainActor.run {
                guard let sessionID = self.sessionIDByMessageId[id],
                      let messages = self.messageStore[sessionID]
                else {
                    return false
                }
                return messages.contains(where: { $0.id == id && !$0.isUser })
            }
            guard hasExactMessage else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }

            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    Task {
                        await finalisationHub.register(
                            id,
                            waiterID: waiterID,
                            cont: cont
                        )
                    }
                }
            } onCancel: {
                Task { await finalisationHub.cancel(id, waiterID: waiterID) }
            }
            try Task.checkCancellation()
        }

        guard let outcome = await finalisationHub.outcome(for: id) else {
            throw OracleContextBuilderCompletionError.missingFinalizationOutcome
        }
        switch outcome {
        case .providerCompleted:
            let content = await MainActor.run { () -> String? in
                guard let sessionID = self.sessionIDByMessageId[id],
                      let message = self.messageStore[sessionID]?.first(where: { $0.id == id && !$0.isUser }),
                      message.isFinalized
                else {
                    return nil
                }
                return message.content
            }
            guard let content else {
                throw OracleContextBuilderCompletionError.missingExactQuery
            }
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OracleContextBuilderCompletionError.emptyProcessedContent
            }
            return content
        case let .providerTerminatedIncomplete(reason):
            throw OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason)
        case .toolRequestOnly:
            throw OracleContextBuilderCompletionError.toolRequestOnly
        case .streamEndedWithoutProviderCompletion:
            throw OracleContextBuilderCompletionError.streamEndedWithoutProviderCompletion
        case .interactiveWatchdog:
            throw OracleContextBuilderCompletionError.interactiveWatchdogFinalization
        case .cancelled:
            throw CancellationError()
        case let .failed(message):
            throw OracleContextBuilderCompletionError.providerStreamFailed(message: message)
        }
    }

    nonisolated func waitUntilMessageFinalised(_ id: UUID) async throws {
        let messageState = await MainActor.run { () -> Bool? in
            guard let sessionID = self.sessionIDByMessageId[id],
                  let messages = self.messageStore[sessionID],
                  let message = messages.first(where: { $0.id == id })
            else {
                return nil
            }
            return message.isFinalized
        }
        if messageState == nil {
            return
        }
        if messageState == true {
            return
        }
        let hubCompleted = await finalisationHub.isCompleted(id)
        if hubCompleted {
            return
        }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task {
                    await finalisationHub.register(
                        id,
                        waiterID: waiterID,
                        cont: cont
                    )
                }
            }
        } onCancel: {
            Task { await finalisationHub.cancel(id, waiterID: waiterID) }
        }
        try Task.checkCancellation()
    }

    // MARK: - Externally Used Methods

    @MainActor
    func setupSendPromptAction() {
        promptViewModel.sendPromptAction = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                await sendPromptFromPromptViewModel()
            }
        }
    }

    /// Deletes the given session from disk and memory, mimicking the old logic.
    /// 1) Remove its file from disk via `chatData`, even if the session has no file URL yet.
    /// 2) Animate removal from `sessions`.
    /// 3) If this was the current session, switch to another or create a new one.
    @MainActor
    func deleteSession(_ session: ChatSession) async {
        guard deletingSessionIDs.insert(session.id).inserted else { return }
        defer { deletingSessionIDs.remove(session.id) }

        sessionSwitchGeneration += 1
        sessionSwitchInProgressID = nil
        if isSessionStreaming(session.id) {
            await cancelAIResponse(in: session.id, skipPartialParseAndSave: true)
        }
        clearMCPSessionUIState(for: session.id)
        // 1) Attempt to delete file from disk. A first save that is still waiting may not have written it yet.
        if session.workspaceID != nil {
            do {
                let (subscription, currentWorkspace) = observeWorkspace(session.workspaceID)
                defer { subscription.cancel() }
                try await chatData.deleteChatSessionFile(session, currentWorkspace: currentWorkspace)
            } catch {
                print("Error deleting chat session file: \(error)")
            }
        }
        #if DEBUG
            await oracleTurnObserverForTesting?(session.id, .chatFileDeleted)
        #endif
        // Another client can start a turn during the waits above. Nothing may suspend between this loop
        // and the removal below.
        while isSessionStreaming(session.id) {
            await cancelAIResponse(in: session.id, skipPartialParseAndSave: true)
        }

        // 2) Remove from in-memory list with animation on the main actor
        withAnimation {
            guard let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
            purgeSessionStorage(session.id)
            sessions.remove(at: idx)

            if let tabID = session.composeTabID,
               workspaceManager.activeChatSessionID(forTabID: tabID) == session.id
            {
                let replacement = sessions
                    .filter { $0.composeTabID == tabID }
                    .sorted(by: { $0.savedAt > $1.savedAt })
                    .first
                workspaceManager.setActiveChatSessionID(replacement?.id, forTabID: tabID)
            }

            // If the deleted session was active, pick a new session or create one
            if session.id == currentSessionID {
                Task { [weak self] in
                    await self?.ensureActiveSessionForCurrentTab(createIfMissing: true)
                }
            }
        }
    }

    @MainActor
    private func handleActiveComposeTabChanged(tabID: UUID?) async {
        refreshSessionLists()
        guard !isSwitchingTabsForSession, let tabID else { return }

        // Restoring tabs posts this notification before the workspace listener lists chats.
        // Creating a blank chat then would replace the binding that protects the saved group.
        await waitForWorkspaceChatLoads()
        guard !workspaceManager.isSwitchingWorkspace, promptViewModel.activeComposeTabID == tabID else { return }
        _ = await ensureActiveSessionForCurrentTab(createIfMissing: true)
    }

    @MainActor
    @discardableResult
    func ensureActiveSessionForCurrentTab(createIfMissing: Bool = true) async -> UUID? {
        guard let tabID = promptViewModel.activeComposeTabID else { return nil }

        if let activeID = workspaceManager.activeChatSessionID(forTabID: tabID) {
            guard let workspace = workspaceManager.activeWorkspace else { return nil }
            let generation = workspaceChatSessionLoadGeneration
            func stillBound() -> Bool {
                !Task.isCancelled && generation == workspaceChatSessionLoadGeneration
                    && workspaceManager.activeWorkspaceID == workspace.id && promptViewModel.activeComposeTabID == tabID
                    && workspaceManager.activeChatSessionID(forTabID: tabID) == activeID
            }
            if !sessions.contains(where: { $0.id == activeID }) {
                do {
                    let chat = try await chatData.findSession(for: workspace, id: activeID.uuidString, composeTabID: tabID)
                    guard stillBound() else { return nil }
                    if let chat, !sessions.contains(where: { $0.id == activeID }) {
                        guard oracleChatStillExists(chat) else { return nil }
                        refreshOracleChat(chat)
                    }
                } catch {
                    guard stillBound() else { return nil }
                    print("Warning: Failed to restore the bound Oracle chat")
                    guard sessions.contains(where: { $0.id == activeID && $0.composeTabID == tabID }) else { return nil }
                }
            }
            if let chat = sessions.first(where: { $0.id == activeID && $0.composeTabID == tabID }) {
                guard chat.workspaceID == workspace.id, await ensureSessionLoadedForBackground(chat) != nil,
                      stillBound() else { return nil }
                await switchToSession(activeID, setActiveForTab: false)
                return currentSessionID == activeID ? activeID : nil
            }
        }

        if let candidate = sessions(forTabID: tabID)
            .sorted(by: { $0.savedAt > $1.savedAt })
            .first
        {
            await switchToSession(candidate.id, setActiveForTab: false)
            guard currentSessionID == candidate.id else { return nil }
            workspaceManager.setActiveChatSessionID(candidate.id, forTabID: tabID)
            return candidate.id
        }

        guard createIfMissing else { return nil }
        await startNewChatSession(tabID: tabID)
        return currentSessionID
    }

    @MainActor
    @discardableResult
    func ensureSessionLoadedForBackground(_ session: ChatSession) async -> ChatSession? {
        let needsLoad = sessionNeedsMessageLoad(session)
        guard needsLoad else { return session }

        if session.isListStub {
            guard let workspace = workspaceManager.activeWorkspace, workspace.id == session.workspaceID,
                  let fileURL = session.fileURL else { return nil }
            let generation = workspaceChatSessionLoadGeneration
            do {
                let file = try await chatData.loadChatSession(id: session.id, for: workspace, source: fileURL)
                // Another window's agent may have continued the chat in a newer run than this row knows.
                let resolved = try session.fileRecord.merge(session, into: file, onlyDetails: true)
                guard resolved.oracleGroup == session.oracleGroup, resolved.composeTabID == session.composeTabID,
                      resolved.agentModeSessionID == session.agentModeSessionID else { return nil }

                // Keep the stub visible until the transcript is ready. Another load may finish first.
                let parsed = await Self.parseStoredMessages(resolved.messages)
                guard workspaceManager.activeWorkspace?.id == workspace.id, !Task.isCancelled,
                      generation == workspaceChatSessionLoadGeneration,
                      let index = sessions.firstIndex(where: { $0.id == session.id }) else { return nil }
                let current = sessions[index]
                if current != session {
                    guard !sessionNeedsMessageLoad(current), current.workspaceID == workspace.id, current.oracleGroup == session.oracleGroup,
                          current.fileURL == fileURL, current.composeTabID == session.composeTabID,
                          current.agentModeSessionID == session.agentModeSessionID else { return nil }
                    return current
                }
                // A workspace restore can list a stub for a chat that already has live messages. It keeps its row and record.
                if installMessages(parsed, for: resolved, replacing: []) {
                    replaceRow(at: index, with: resolved)
                }
                if currentSessionID == session.id {
                    setDisplayedSession(session.id)
                }
                return sessions[index]
            } catch {
                print("Warning: Failed to load full session for background use: \(error)")
                return nil
            }
        }

        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        }
        await reloadSessionFromMemory(session)
        return sessions.first { $0.id == session.id }
    }

    @MainActor
    func ensureTabForSession(_ session: ChatSession) async -> UUID? {
        if let tabID = session.composeTabID,
           workspaceManager.composeTab(with: tabID) != nil
        {
            return tabID
        }

        guard let newTab = await promptViewModel.createBackgroundComposeTab(
            strategy: .blank,
            name: session.name
        ) else { return nil }

        var updatedTab = newTab
        updatedTab.selection = StoredSelection(
            selectedPaths: session.selectedFilePaths,
            slices: [:],
            codemapAutoEnabled: true
        )
        // Note: Chat session prompt IDs are managed separately from compose tab meta prompts.
        // Don't write session.selectedPromptIDs into tab.selectedMetaPromptIDs as they are
        // different concepts (chat prompts vs copy/clipboard meta prompts).
        updatedTab.activeSubView = nil
        workspaceManager.updateComposeTabStoredOnly(updatedTab)

        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].composeTabID = updatedTab.id
            refreshSessionLists()
            scheduleDetailsAutosave(for: sessions[idx])
        }

        return updatedTab.id
    }

    @MainActor
    func assignSession(_ sessionID: UUID, toTabID tabID: UUID, setActiveForTab: Bool) async {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[idx].composeTabID = tabID
        refreshSessionLists()
        if setActiveForTab {
            workspaceManager.setActiveChatSessionID(sessionID, forTabID: tabID)
        }
        scheduleDetailsAutosave(for: sessions[idx])
    }

    // MARK: - Workspace Switch Handling

    @MainActor
    private func handleWorkspaceSwitched(to newWorkspace: WorkspaceModel?) async {
        workspaceChatSessionLoadGeneration += 1
        let chatSessionLoadGeneration = workspaceChatSessionLoadGeneration

        #if DEBUG
            let chatWorkspaceSwitchStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
            WorkspaceRestorePerfLog.event(
                "chat.workspaceSwitch.begin",
                fields: [
                    "workspaceID": WorkspaceRestorePerfLog.shortID(newWorkspace?.id),
                    "hasWorkspace": "\(newWorkspace != nil)",
                    "sessionsBefore": "\(sessions.count)",
                    "currentSessionID": WorkspaceRestorePerfLog.shortID(currentSessionID)
                ]
            )
        #endif
        // Another window can advance a saved group while this workspace is closed.
        for chat in sessions {
            retireSavedOracleTurn(of: chat)
        }

        // If there's no new workspace, clear sessions or do fallback
        guard let workspace = newWorkspace else {
            // Clear sessions
            #if DEBUG
                let clearStateStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
            #endif
            sessions.removeAll()
            dropMessagesSafely()
            clearAllSessionStorage()
            currentSessionID = nil
            #if DEBUG
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.clearState",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(nil),
                        "duration": clearStateStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(nil),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": WorkspaceRestorePerfLog.shortID(currentSessionID),
                        "outcome": "clearedNoWorkspace",
                        "duration": chatWorkspaceSwitchStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 1) Clear any current sessions
        #if DEBUG
            let clearStateStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        sessions.removeAll()
        dropMessagesSafely()
        clearAllSessionStorage()
        currentSessionID = nil
        #if DEBUG
            WorkspaceRestorePerfLog.event(
                "chat.workspaceSwitch.clearState",
                fields: [
                    "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                    "duration": clearStateStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 2) Load the newly active workspace's visible chats.
        #if DEBUG
            var listedFiles: [URL] = []
            let listSessionsStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        do {
            let files = try await chatData.listChatSessions(for: workspace)
            #if DEBUG
                listedFiles = files
            #endif
            #if DEBUG
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                        "fileCount": "\(files.count)",
                        "outcome": "success",
                        "duration": listSessionsStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            #if DEBUG
                let loadStubsStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
            #endif
            let batch = await chatData.loadChatSessionStubs(
                from: files,
                for: workspace,
                maxConcurrent: workspaceSwitchChatStubLoadConcurrency
            )

            guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
                  workspaceManager.activeWorkspace?.id == workspace.id
            else {
                #if DEBUG
                    WorkspaceRestorePerfLog.event(
                        "chat.workspaceSwitch.loadStubs",
                        fields: [
                            "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                            "fileCount": "\(files.count)",
                            "loaded": "\(batch.loadedCount)",
                            "failed": "\(batch.failedCount)",
                            "mode": "boundedConcurrent",
                            "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                            "outcome": "staleDiscarded",
                            "duration": loadStubsStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                    WorkspaceRestorePerfLog.event(
                        "chat.workspaceSwitch.end",
                        fields: [
                            "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                            "sessionsAfter": "\(sessions.count)",
                            "currentSessionID": WorkspaceRestorePerfLog.shortID(currentSessionID),
                            "outcome": "staleDiscarded",
                            "duration": chatWorkspaceSwitchStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return
            }

            for failure in batch.failures {
                print("Could not load session at \(failure.fileURL): \(failure.message)")
            }
            sessions = batch.sessions
            #if DEBUG
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.loadStubs",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                        "fileCount": "\(batch.requestedCount)",
                        "loaded": "\(batch.loadedCount)",
                        "failed": "\(batch.failedCount)",
                        "mode": "boundedConcurrent",
                        "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                        "outcome": "success",
                        "duration": loadStubsStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } catch {
            #if DEBUG
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                        "fileCount": "\(listedFiles.count)",
                        "outcome": "error",
                        "duration": listSessionsStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            print("Error listing chat sessions in new workspace: \(error)")
        }

        guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
              workspaceManager.activeWorkspace?.id == workspace.id
        else {
            #if DEBUG
                WorkspaceRestorePerfLog.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": WorkspaceRestorePerfLog.shortID(currentSessionID),
                        "outcome": "staleBeforeEnsureActiveSession",
                        "duration": chatWorkspaceSwitchStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // The call below will create a fresh "New Chat". We do NOT want to
        // autosave that blank session immediately, otherwise it would clobber
        // the workspace’s restored file selection.  Set a one-shot guard flag.
        skipAutosaveCurrentSessionOnce = true

        #if DEBUG
            let ensureActiveSessionStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        await ensureActiveSessionForCurrentTab(createIfMissing: true)
        #if DEBUG
            WorkspaceRestorePerfLog.event(
                "chat.workspaceSwitch.ensureActiveSession",
                fields: [
                    "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                    "duration": ensureActiveSessionStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            WorkspaceRestorePerfLog.event(
                "chat.workspaceSwitch.end",
                fields: [
                    "workspaceID": WorkspaceRestorePerfLog.shortID(workspace.id),
                    "sessionsAfter": "\(sessions.count)",
                    "currentSessionID": WorkspaceRestorePerfLog.shortID(currentSessionID),
                    "outcome": "completed",
                    "duration": chatWorkspaceSwitchStartMS.map { WorkspaceRestorePerfLog.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    // MARK: - Session Management

    /// Creates a brand-new ChatSession object, clearing the in-memory messages.
    /// If there’s an old session with unsaved messages, tries to save it first.
    @MainActor
    @discardableResult
    func startNewChatSession(
        id: UUID = UUID(),
        name: String = "New Chat",
        tabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        activateInUI: Bool = true,
        setActiveForTab: Bool = true,
        oracleGroup: OracleGroupMembership? = nil,
        reuseBlankSession: Bool = true,
        requireLiveBlank: Bool = false
    ) async -> UUID? {
        let resolvedTabID = tabID ?? promptViewModel.activeComposeTabID

        // Only an ordinary blank chat can be reused. Each Oracle lane has a reserved ID.
        if reuseBlankSession, let existingIndex = sessions.firstIndex(where: {
            $0.oracleGroup == nil &&
                $0.name == name &&
                !deletingSessionIDs.contains($0.id) &&
                ($0.fileURL == nil || oracleChatStillExists($0)) &&
                $0.effectiveMessageCount == 0 &&
                $0.composeTabID == resolvedTabID &&
                $0.agentModeSessionID == agentModeSessionID &&
                $0.agentModeRunID == agentModeRunID &&
                (!requireLiveBlank || (!isSessionStreaming($0.id) && liveMessageCount(for: $0.id) == 0))
        }) {
            let existingID = sessions[existingIndex].id
            if setActiveForTab, let resolvedTabID {
                workspaceManager.setActiveChatSessionID(existingID, forTabID: resolvedTabID)
            }
            // A session can have unsaved messages even when its stored history is empty.
            if activateInUI || existingID != currentSessionID,
               liveMessageCount(for: existingID) == 0, !isSessionStreaming(existingID)
            {
                sessions[existingIndex].preferredAIModel = promptViewModel.configuredChatModelRaw()
                if activateInUI {
                    // Even a matching override would mask later changes to the default.
                    promptViewModel.restorePreferredModelForSession(nil)
                }
            }
            if activateInUI {
                currentSessionID = existingID
                setDisplayedSession(existingID)
                promptViewModel.selectedPromptIDsForChat.removeAll()
                promptViewModel.updateSelectedInstructions()
                unloadNonCurrentSessions()
            }
            return existingID
        }

        // Attempt saving the existing session if we have unsaved messages
        if let existingSession = currentSession {
            let hasMessages = !(messageStore[existingSession.id]?.isEmpty ?? messages.isEmpty)
            if hasMessages, !isSessionStreaming(existingSession.id) {
                autosaveChatHistory(for: existingSession.id)
            }
        }

        if activateInUI {
            // After the autosave above, which records the outgoing chat's visible model.
            promptViewModel.restorePreferredModelForSession(nil)
            promptViewModel.selectedPromptIDsForChat.removeAll()
            promptViewModel.updateSelectedInstructions()
        }

        // Capture current selections so the session restores them later
        let currentSelectedPaths: [String]
        let currentSelectedPrompts: [UUID]
        if !activateInUI, let resolvedTabID,
           let tab = workspaceManager.composeTab(with: resolvedTabID)
        {
            currentSelectedPaths = tab.selection.selectedPaths
            currentSelectedPrompts = tab.selectedMetaPromptIDs
        } else {
            currentSelectedPaths = promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            currentSelectedPrompts = Array(promptViewModel.selectedPromptIDs)
        }
        let preferredModelName = promptViewModel.configuredChatModelRaw()
        let selectedChatPresetId = promptViewModel.selectedChatPresetID

        let newSession = ChatSession(
            id: id,
            workspaceID: workspaceManager.activeWorkspace?.id,
            composeTabID: resolvedTabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            name: name,
            selectedFilePaths: currentSelectedPaths,
            selectedPromptIDs: currentSelectedPrompts,
            preferredAIModel: preferredModelName,
            selectedChatPresetID: selectedChatPresetId,
            oracleGroup: oracleGroup
        )
        sessions.append(newSession)
        if setActiveForTab, let resolvedTabID {
            workspaceManager.setActiveChatSessionID(newSession.id, forTabID: resolvedTabID)
        }
        ensureSessionStorage(newSession.id)
        if activateInUI {
            currentSessionID = newSession.id
            dropMessagesSafely()
            setDisplayedSession(newSession.id)
            updateLatestTokenCounts()
            // Unload non-current sessions to reduce memory pressure
            unloadNonCurrentSessions()
        }
        return newSession.id
    }

    // MARK: - Clone Sessions for Agent Fork

    /// Clones all tab-scoped chat sessions (Oracle) from one compose tab to another.
    /// Creates deep copies with new IDs, sets `composeTabID` to the destination, persists them,
    /// and optionally sets the destination tab's active chat session to the clone of the source's active session.
    ///
    /// - Parameters:
    ///   - sourceTabID: The compose tab to copy sessions from.
    ///   - destTabID: The compose tab to copy sessions into.
    ///   - setActiveSessionToClonedSourceActive: When true (default), sets the destination tab's
    ///     `activeChatSessionID` to the clone of the source tab's active chat session.
    /// - Returns: A mapping of source session ID → cloned session ID.
    @MainActor
    @discardableResult
    func cloneChatSessions(
        fromTabID sourceTabID: UUID,
        toTabID destTabID: UUID,
        setActiveSessionToClonedSourceActive: Bool = true
    ) async throws -> [UUID: UUID] {
        let sourceSessions = sessions(forTabID: sourceTabID)
        guard !sourceSessions.isEmpty else { return [:] }

        let sourceActiveID = workspaceManager.activeChatSessionID(forTabID: sourceTabID)
        var idMapping: [UUID: UUID] = [:]

        for sourceSession in sourceSessions {
            // Force-load the full session to avoid copying empty stubs
            guard let fullSession = await ensureSessionLoadedForBackground(sourceSession) else {
                print("[OracleVM] Warning: skipping session \(sourceSession.id) (\(sourceSession.name)) during fork clone — could not load")
                continue
            }

            let clonedID = UUID()

            // StoredMessage is a value type — copy directly.
            // Use the fully-loaded session's messages (StoredMessage) rather than
            // the live messageStore (AIChatMessage) since we're creating a ChatSession.
            var cloned = ChatSession(
                id: clonedID,
                workspaceID: fullSession.workspaceID,
                composeTabID: destTabID,
                // Handoff clones become destination-tab legacy history. Keeping source
                // Agent Mode ownership would hide them from the destination owner-filtered UI.
                agentModeSessionID: nil,
                agentModeRunID: nil,
                name: fullSession.name,
                savedAt: Date(),
                fileURL: nil,
                messages: fullSession.messages,
                selectedFilePaths: fullSession.selectedFilePaths,
                selectedPromptIDs: fullSession.selectedPromptIDs,
                preferredAIModel: fullSession.preferredAIModel.map(promptViewModel.newChatModelRaw(copying:)),
                selectedChatPresetID: fullSession.selectedChatPresetID
            )

            // Persist the clone and capture the file URL so the stub can resolve it later
            do {
                let url = try await autosaveSession(cloned)
                cloned.fileURL = url
            } catch {
                print("[OracleVM] Warning: failed to persist cloned session \(clonedID): \(error)")
                continue
            }

            // Register as a list stub in memory (lazy-loaded when activated)
            sessions.append(cloned.listStub())
            idMapping[fullSession.id] = clonedID
        }

        // Set destination tab's active chat session to the clone of the source active.
        // If the source active wasn't cloned (or was nil), fall back to the first clone
        // to prevent ensureActiveSessionForCurrentTab from creating a blank "New Chat".
        if setActiveSessionToClonedSourceActive, !idMapping.isEmpty {
            let clonedActive: UUID = if let srcActive = sourceActiveID, let mapped = idMapping[srcActive] {
                mapped
            } else {
                // Deterministic fallback: use the clone of the first source session
                idMapping[sourceSessions.first!.id] ?? idMapping.values.first!
            }
            workspaceManager.setActiveChatSessionID(clonedActive, forTabID: destTabID)
        }

        refreshSessionLists()
        return idMapping
    }

    /// Forks the chat that shows the message and returns the new chat's ID. Fork copies message IDs, so the message
    /// alone can't identify that chat. The fork is saved in any case. It becomes the active chat only if `mayShow` allows
    /// it and it doesn't belong to an agent.
    @MainActor
    @discardableResult
    func forkChatSession(from messageId: UUID, in sessionID: UUID, mayShow: () -> Bool = { true }) async -> UUID? {
        guard let originalSession = sessions.first(where: { $0.id == sessionID }) else {
            print("Error: Could not find the chat to fork from.")
            return nil
        }

        // Find the index of the message to fork from
        let liveMessages = messagesSnapshot(for: sessionID)
        guard let forkMessageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else {
            print("Error: Could not find the message to fork from in its chat.")
            return nil
        }

        // The next switch saves the active chat's messages, even in the first chat of a workspace.
        if sessionID == currentSessionID {
            skipAutosaveCurrentSessionOnce = false
        }
        // This saves only the original's name, tab and owner.
        do {
            try await autosaveSession(originalSession, onlyDetails: true)
        } catch {
            print("Warning: Failed to save original session before forking: \(error)")
            // Continue anyway, but log the warning
        }
        // The fork belongs in the same list as its original.
        guard sessions.contains(where: { $0.id == sessionID }) else { return nil }

        // Create the list of messages for the new session (up to and including the fork point)
        let copiedMessages = Array(liveMessages.prefix(through: forkMessageIndex))

        // Determine a unique name for the forked session
        // First, extract the base name by removing any existing fork indicators
        let baseName: String
        let existingForkMatch = originalSession.name.range(of: #" \(Forked(?: \d+)?\)$"#, options: .regularExpression)
        if let match = existingForkMatch {
            baseName = String(originalSession.name[..<match.lowerBound])
        } else {
            baseName = originalSession.name
        }

        // Find the highest fork count for this base name
        var maxForkCount = 0
        for session in sessions {
            if session.name == baseName {
                // Base name exists without fork indicator
                maxForkCount = max(maxForkCount, 0)
            } else if session.name.hasPrefix(baseName + " (Forked") {
                // Extract the fork count from the name
                if session.name == baseName + " (Forked)" {
                    maxForkCount = max(maxForkCount, 1)
                } else if let countMatch = session.name.range(of: #"\(Forked (\d+)\)$"#, options: .regularExpression) {
                    let countStr = session.name[countMatch].dropFirst("(Forked ".count).dropLast(")".count)
                    if let count = Int(countStr) {
                        maxForkCount = max(maxForkCount, count)
                    }
                }
            }
        }

        // Create the new name with the next fork count
        let nextForkCount = maxForkCount + 1
        let newName = nextForkCount == 1 ? "\(baseName) (Forked)" : "\(baseName) (Forked \(nextForkCount))"

        // Create the new forked session
        let newSession = ChatSession(
            id: UUID(), // New unique ID
            workspaceID: originalSession.workspaceID,
            composeTabID: originalSession.composeTabID,
            // The agent's popover offers the fork. Without a run ID, the agent's next question never continues it.
            agentModeSessionID: originalSession.agentModeSessionID,
            name: newName,
            savedAt: Date(),
            fileURL: nil, // New session, no file yet
            messages: Self.storedMessages(from: copiedMessages),
            selectedFilePaths: originalSession.selectedFilePaths, // Or maybe capture current selection? Decide based on desired UX
            selectedPromptIDs: originalSession.selectedPromptIDs, // Same as above
            preferredAIModel: originalSession.preferredAIModel.map(promptViewModel.newChatModelRaw(copying:)),
            selectedChatPresetID: originalSession.selectedChatPresetID
        )

        // The fork is saved even if it doesn't become the active chat.
        sessions.append(newSession)
        // No file holds the reasoning, so the fork takes the live messages.
        installMessages(copiedMessages, for: newSession)
        saveSessionRow(newSession)
        guard newSession.agentModeSessionID == nil else {
            // The popover shows it next, or a message goes to it. Without this, its first save would unload it.
            noteRecentlyDisplayedSession(newSession.id)
            return newSession.id
        }
        guard mayShow() else { return newSession.id }
        await switchToSession(newSession.id)

        // As the active chat, the fork takes over the window's files and prompts.
        if currentSessionID == newSession.id {
            autosaveChatHistory()
        }
        return newSession.id
    }

    /// Shows the fork of an agent's chat in the tab's Oracle popover, because it isn't the active chat.
    @MainActor
    func showForkInPopover(_ id: UUID?) {
        guard let chat = sessions.first(where: { $0.id == id }), chat.agentModeSessionID != nil,
              let route = AgentOraclePopoverRoute(
                  openContext: AgentOracleOpenContext(
                      windowID: promptViewModel.windowID, workspaceID: chat.workspaceID, tabID: chat.composeTabID
                  ),
                  chatID: chat.id.uuidString
              ) else { return }
        NotificationCenter.default.post(name: .showAgentOraclePopover, object: nil, userInfo: route.notificationUserInfo)
    }

    @MainActor
    func switchToSession(_ id: UUID, setActiveForTab: Bool = true) async {
        guard currentSessionID != id, let existingSession = sessions.first(where: { $0.id == id }) else { return }

        sessionSwitchGeneration += 1
        let switchGeneration = sessionSwitchGeneration
        sessionSwitchInProgressID = id

        pinSession(id)
        defer {
            unpinSession(id, unload: false)
            if sessionSwitchGeneration == switchGeneration {
                sessionSwitchInProgressID = nil
            }
        }

        // Autosave – but *skip once* if this is the implicit blank chat that was
        // created right after a workspace switch.
        if skipAutosaveCurrentSessionOnce {
            skipAutosaveCurrentSessionOnce = false // consume the ticket
        } else if let currentSessionID, !isSessionStreaming(currentSessionID) {
            autosaveChatHistory(for: currentSessionID)
        }

        guard let resolvedSession = await ensureSessionLoadedForBackground(existingSession), sessionSwitchGeneration == switchGeneration else { return }
        let targetTabID = await ensureTabForSession(resolvedSession)
        guard sessionSwitchGeneration == switchGeneration else { return }
        if setActiveForTab, let targetTabID {
            workspaceManager.setActiveChatSessionID(id, forTabID: targetTabID)
        }

        if let targetTabID,
           promptViewModel.activeComposeTabID != targetTabID
        {
            isSwitchingTabsForSession = true
            await promptViewModel.switchComposeTab(targetTabID)
            isSwitchingTabsForSession = false
        }
        guard sessionSwitchGeneration == switchGeneration else { return }

        currentSessionID = id
        setDisplayedSession(id)
        updateLatestTokenCounts()
        updateUpcomingInputTokenText()
        guard sessionSwitchGeneration == switchGeneration, let currentSession, currentSession.id == id else { return }
        await workspaceManager.restoreChatSessionState(currentSession, restoreSelection: false)
        guard sessionSwitchGeneration == switchGeneration else { return }
        unloadNonCurrentSessions()
    }

    @MainActor
    func reloadCurrentSession() async {
        if let currentSessionID, isSessionStreaming(currentSessionID) {
            print("Cannot reload current session while AI streaming is in progress.")
            return
        }
        guard let session = currentSession else {
            print("No current session to reload.")
            return
        }

        dropMessagesSafely()
        if let fileURL = session.fileURL {
            await loadChatSession(from: fileURL)
        } else {
            await reloadSessionFromMemory(session, replacing: messageStore[session.id] ?? [])
        }
    }

    /// Recompute *all* prompt- vs. completion-token totals, divide by 1 000, and show "k" notation
    @MainActor
    private func updateLatestTokenCounts() {
        // Cancel any in-flight calculation first
        latestTokenCountsTask?.cancel()

        // Snapshot the data we need on the main thread first
        let aiMessagesSnapshot = messages.filter { !$0.isUser }

        // Spawn the heavy work in background and keep a handle
        let task = Task.detached { [weak self] in
            guard let self else { return }

            // Filter only messages that already have counts
            let aiMessagesWithCounts = aiMessagesSnapshot.filter {
                $0.promptTokens != nil && $0.completionTokens != nil
            }

            // If nothing finalised yet – fallback quickly
            guard !aiMessagesWithCounts.isEmpty else {
                await MainActor.run {
                    self.tokenDisplayText = ""
                    // Clear handle – finished
                    self.latestTokenCountsTask = nil
                }
                return
            }

            // Sum tokens & costs
            let totalInput = aiMessagesWithCounts.reduce(0) { $0 + ($1.promptTokens ?? 0) }
            let totalOutput = aiMessagesWithCounts.reduce(0) { $0 + ($1.completionTokens ?? 0) }
            let totalCost = aiMessagesWithCounts.compactMap(\.cost).reduce(0, +)

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display: String = {
                if totalCost > 0 {
                    let costStr = String(format: "%.3f", totalCost)
                    return "Total tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out | ~$\(costStr)"
                } else {
                    return "Total Tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out"
                }
            }()

            // Publish back on main thread
            await MainActor.run {
                self.tokenDisplayText = display
                // Clear handle – finished
                self.latestTokenCountsTask = nil
            }
        }
        latestTokenCountsTask = task
    }

    // MARK: - Message Cleanup Helpers

    @MainActor
    private func clearMessagesGradually() {
        messageReaper.drain(&messages)
    }

    @MainActor
    private func dropMessagesSafely() {
        isBatchLoadingMessages = true
        defer { isBatchLoadingMessages = false }
        let messageIds = Set(messages.map(\.id))
        clearMessagesGradually()
        for id in messageIds {
            if let sessionID = sessionIDByMessageId[id],
               streamingSessions.contains(sessionID)
            {
                continue
            }
        }
        // Reserve for upcoming load; avoids thrash on re-fill
        messages.reserveCapacity(512)
    }

    @MainActor
    private func unloadNonCurrentSessions() {
        guard let currentSessionID else { return }
        let pinnedSessions = Set(pinnedSessionRefCounts.keys)
        let recentSessions = Set(recentDisplayedSessionIDs.prefix(recentDisplayedSessionLimit))
        // Unloading a row that is newer than its file would lose the newer state.
        let protectedSessions = Set([currentSessionID]).union(streamingSessions).union(pinnedSessions).union(recentSessions).union(unsavedRows.keys)

        for idx in sessions.indices {
            guard !protectedSessions.contains(sessions[idx].id) else { continue }
            // Only stub sessions that have a fileURL (so they can be reloaded)
            guard sessions[idx].fileURL != nil else { continue }
            // Skip sessions that are already stubs
            guard !sessions[idx].isListStub else { continue }

            sessions[idx] = sessions[idx].listStub()
        }

        for sessionID in messageStore.keys where !protectedSessions.contains(sessionID) {
            purgeSessionStorage(sessionID)
        }
    }

    // MARK: - Load/Save from Disk

    /// Loads the specified file (a ChatSession JSON) from disk, then updates in-memory.
    func loadChatSession(from fileURL: URL) async {
        do {
            guard let workspace = workspaceManager.activeWorkspace else { return }
            let original = sessions.first { $0.fileURL == fileURL }.flatMap { messageStore[$0.id] } ?? []
            let session = try await chatData.loadChatSession(from: fileURL, for: workspace)
            guard workspaceManager.activeWorkspace?.id == workspace.id else { return }
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx] = session
            } else {
                sessions.append(session)
            }
            currentSessionID = session.id
            await reloadSessionFromMemory(session, replacing: original)
            unloadNonCurrentSessions()
            promptViewModel.MarkDirty()
        } catch {
            print("Error loading chat session: \(error)")
        }
    }

    /// A lane can be deleted while another loads. The window's list can also omit chats that still exist.
    func oracleChatStillExists(_ chat: ChatSession) -> Bool {
        guard !deletingSessionIDs.contains(chat.id), let url = chat.fileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The ID of the latest Oracle chat that an earlier run of the caller's agent session has in this tab, once per run. Only
    /// chats in this window's list count. For a group, it's the first chat, because a follow-up there goes to all of them.
    func earlierOracleChatID(
        tabID: UUID, workspaceID: UUID?, agentModeSessionID: UUID?, agentModeRunID: UUID?, runIsCurrent: @MainActor () -> Bool
    ) -> String? {
        guard let workspaceID, let agentModeSessionID, let agentModeRunID, runIsCurrent(),
              runsToldOfAnEarlierChat[tabID] != agentModeRunID else { return nil }
        func canContinue(_ chat: ChatSession) -> Bool {
            // The guard above has checked that the run is the session's current one.
            chat.workspaceID == workspaceID && Self.sessionBelongsToResolvedTab(chat, tabID: tabID)
                && Self.sessionMatchesOracleOwnerForExplicitContinuation(
                    chat, agentModeSessionID: agentModeSessionID, agentModeRunID: agentModeRunID, runIsCurrent: true
                )
                && chat.hasMessages && !isSessionStreaming(chat.id) && oracleChatStillExists(chat)
        }
        let earlier = sessions.sorted { $0.savedAt > $1.savedAt }.first { chat in
            // A fork has no run until the agent continues it.
            guard let run = chat.agentModeRunID, run != agentModeRunID, canContinue(chat) else { return false }
            guard let group = chat.oracleGroup else { return true }
            return !Self.runningOracleGroupIDs.contains(group.groupID) && group.members.allSatisfy { member in
                sessions.contains { $0.id == member.chatID && $0.sharesOracleGroup(with: chat) && canContinue($0) }
            }
        }
        guard let earlier else { return nil }
        runsToldOfAnEarlierChat[tabID] = agentModeRunID
        return (earlier.oracleGroup?.members.first?.chatID ?? earlier.id).uuidString
    }

    @MainActor
    func refreshOracleChat(_ chat: ChatSession) {
        if let index = sessions.firstIndex(where: { $0.id == chat.id }) {
            let cached = sessions[index]
            // An unloaded list stub has no local edits. A loaded chat can have an unsaved question or edit.
            if !cached.isListStub, let live = messageStore[chat.id],
               unsavedRows[chat.id] != nil || !live.elementsEqual(cached.messages, by: { $0.id == $1.id && $0.content == $1.rawText })
            {
                return
            }
            replaceRow(at: index, with: chat)
        } else {
            sessions.append(chat)
        }

        let loaded = chat.messages.sorted { $0.sequenceIndex < $1.sequenceIndex }.map(Self.parseSingleRawMessage)
        installMessages(loaded, for: chat)
        if currentSessionID == chat.id {
            setDisplayedSession(chat.id)
        }
    }

    /// `newer` is the row's chat as its file has it. The file can hold a later turn of its group, from another window.
    private func replaceRow(at index: Int, with newer: ChatSession) {
        if let later = newer.oracleLaneOutcome?.turnID, later != sessions[index].oracleLaneOutcome?.turnID {
            retireSavedOracleTurn(of: sessions[index])
        }
        sessions[index] = newer
    }

    @discardableResult
    private func installMessages(_ newSortedMessages: [AIChatMessage], for session: ChatSession, replacing expected: [AIChatMessage]? = nil) -> Bool {
        let live = messageStore[session.id]
        // Unloading removes the entry. Resending the only turn can leave it empty.
        // Rebuilding an answer can reset its revision count without changing its ID.
        if let expected, let live, !live.elementsEqual(expected, by: { $0 == $1 && $0.content == $1.content }) {
            if let index = sessions.firstIndex(where: { $0.id == session.id }) {
                var updated = sessions[index]
                updated.messages = Self.storedMessages(from: live)
                updated.messageCount = nil
                // The row now matches the live answer even if the file still has the old one. Messages that this window
                // hasn't changed since it last read or saved them are no unsaved changes.
                if !updated.fileRecord.holds(updated.messages) {
                    unsavedRows[session.id] = UUID()
                }
                sessions[index] = updated
            }
            return false
        }

        nextSequenceIndexBySession[session.id] = (newSortedMessages.last?.sequenceIndex ?? -1) + 1
        for message in live ?? [] {
            sessionIDByMessageId.removeValue(forKey: message.id)
        }
        // No file holds the reasoning, so an answer that stays the same keeps it.
        var installed = newSortedMessages
        for old in live ?? [] where !old.reasoningContent.isEmpty {
            if let index = installed.firstIndex(where: { $0.id == old.id && $0.content == old.content && $0.reasoningContent.isEmpty }) {
                installed[index].updateReasoningContent(old.reasoningContent)
            }
        }
        objectWillChange.send()
        messageStore[session.id] = installed
        for msg in installed {
            registerMessage(msg.id, sessionID: session.id)
        }
        transcriptUpdates.send(session.id)
        return true
    }

    private nonisolated static func parseStoredMessages(_ messages: [StoredMessage]) async -> [AIChatMessage] {
        var newMessages = [AIChatMessage]()
        await withTaskGroup(of: AIChatMessage?.self) { group in
            for storedMsg in messages {
                group.addTask {
                    Self.parseSingleRawMessage(storedMsg)
                }
            }
            for await parsedResult in group {
                if let parsedMessage = parsedResult {
                    newMessages.append(parsedMessage)
                }
            }
        }

        return newMessages.sorted { $0.sequenceIndex < $1.sequenceIndex }
    }

    @MainActor
    private func reloadSessionFromMemory(_ session: ChatSession, replacing original: [AIChatMessage] = []) async {
        let shouldAffectDisplayed = (session.id == currentSessionID)
        if shouldAffectDisplayed {
            // This clears only the displayed copy. The stored messages stay, because `installMessages` takes the reasoning from them.
            isBatchLoadingMessages = true
            clearMessagesGradually()
        }

        let newSortedMessages = await Self.parseStoredMessages(session.messages)
        if installMessages(newSortedMessages, for: session, replacing: original) {
            withSessionMessages(session.id) { msgs in
                for index in msgs.indices where !msgs[index].isUser {
                    msgs[index].setIsFinalized(true)
                }
            }
        }

        // Refresh the displayed chat even when we kept its newer messages.
        if shouldAffectDisplayed {
            isBatchLoadingMessages = false
            guard currentSessionID == session.id else { return }
            setDisplayedSession(session.id)
            updateLatestTokenCounts()
            updateUpcomingInputTokenText()
            await workspaceManager.restoreChatSessionState(session, restoreSelection: false)
        }

        // (updateUpcomingInputTokenText already called above)
    }

    /*
     @MainActor
     func refreshSavedHistoryList() {
     	_ = chatHistoryManager.listSavedHistories()
     }
     */

    /// Returns the newly saved file URL for a given session, if successful.
    /// If the session has no workspace assigned, fails.
    /// `onlyDetails` is for a rename or a move, whose copy can lack messages or have older ones than the file.
    @discardableResult
    func autosaveSession(_ session: ChatSession, onlyDetails: Bool = false) async throws -> URL {
        guard !deletingSessionIDs.contains(session.id) else { throw CancellationError() }

        // Must have a workspace
        guard let wsId = session.workspaceID,
              let ws = workspaceManager.workspaces.first(where: { $0.id == wsId })
        else {
            throw ChatSessionError.invalidFilename("Session is missing a valid workspaceID.")
        }

        let (subscription, currentWorkspace) = observeWorkspace(wsId)
        defer { subscription.cancel() }
        return try await chatData.saveChatSession(session, for: ws, currentWorkspace: currentWorkspace, onlyDetails: onlyDetails)
    }

    private func observeWorkspace(_ id: UUID?) -> (AnyCancellable, @Sendable () throws -> WorkspaceModel) {
        let current = OSAllocatedUnfairLock<WorkspaceModel?>(initialState: nil)
        let subscription = workspaceManager.$workspaces.sink { workspaces in
            current.withLock { $0 = workspaces.first { $0.id == id } }
        }
        return (subscription, {
            guard let workspace = current.withLock({ $0 }) else { throw CocoaError(.fileNoSuchFile) }
            return workspace
        })
    }

    // MARK: - Loading All Sessions

    /// Refresh the active workspace's chats after scheduled switch restoration completes.
    @MainActor
    func loadSessionsFromWorkspace() async {
        await waitForWorkspaceChatLoads()
        await handleWorkspaceSwitched(to: workspaceManager.activeWorkspace)
    }

    @MainActor
    private func waitForWorkspaceChatLoads() async {
        // An older switch task can enter after this call and supersede its load generation.
        // Join every scheduled restoration before starting the awaited refresh.
        while !workspaceChatSessionLoadTasks.isEmpty {
            for task in Array(workspaceChatSessionLoadTasks.values) {
                await task.value
            }
        }
    }

    // MARK: - Autosave

    func savedSessionIndex(_ snapshot: ChatSession, url: URL) -> Int? {
        guard snapshot.fileURL == nil || snapshot.fileURL == url else { return nil }
        return sessions.firstIndex {
            $0.id == snapshot.id && $0.workspaceID == snapshot.workspaceID &&
                ($0.fileURL == snapshot.fileURL || $0.fileURL == url)
        }
    }

    func scheduleTrackedAutosave(
        for session: ChatSession,
        operation: @escaping @MainActor () async -> Void
    ) {
        guard !deletingSessionIDs.contains(session.id), let workspaceID = session.workspaceID else { return }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            await operation()
            self?.finishTrackedAutosave(workspaceID: workspaceID, taskID: taskID)
        }
        autosaveTasksByWorkspaceID[workspaceID, default: [:]][taskID] = task
    }

    /// Saves a new tab or owner without the messages, which the copy can lack.
    func scheduleDetailsAutosave(for session: ChatSession) {
        scheduleTrackedAutosave(for: session) { [weak self] in
            _ = try? await self?.autosaveSession(session, onlyDetails: true)
        }
    }

    func drainTrackedAutosaves(for workspaceID: UUID) async {
        while let tasks = autosaveTasksByWorkspaceID[workspaceID], !tasks.isEmpty {
            for task in tasks.values {
                await task.value
            }
        }
    }

    private func finishTrackedAutosave(workspaceID: UUID, taskID: UUID) {
        autosaveTasksByWorkspaceID[workspaceID]?.removeValue(forKey: taskID)
        if autosaveTasksByWorkspaceID[workspaceID]?.isEmpty == true {
            autosaveTasksByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// Update the current session’s data from in-memory `messages` & tasks, then save to disk.
    @MainActor
    func autosaveChatHistory() {
        guard let currentSessionID else { return }
        autosaveChatHistory(for: currentSessionID)
    }

    @MainActor
    func autosaveChatHistory(for sessionID: UUID, force: Bool = false) {
        guard !deletingSessionIDs.contains(sessionID) else { return }

        // ------------------------------------------------------------------
        // 0️⃣  Preconditions
        // ------------------------------------------------------------------
        guard let session = sessions.first(where: { $0.id == sessionID }), session.workspaceID != nil,
              let liveMessages = messageStore[sessionID] ?? (sessionID == currentSessionID ? messages : nil)
        else {
            return
        }

        // ------------------------------------------------------------------
        // 1️⃣  Fast‑path: detect "no changes" and bail early
        // ------------------------------------------------------------------
        let usesPromptSelections = Self.shouldUseLivePromptStateForAutosave(
            sessionID: sessionID,
            currentSessionID: currentSessionID,
            sessionComposeTabID: session.composeTabID,
            activeComposeTabID: promptViewModel.activeComposeTabID
        )
        let selectedFilePaths = usesPromptSelections
            ? promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            : session.selectedFilePaths
        let selectedPromptIDs = usesPromptSelections
            ? Array(promptViewModel.selectedPromptIDsForChat)
            : session.selectedPromptIDs

        let storedMessages = Self.storedMessages(from: liveMessages)
        let rowMessages = Self.savedForm(of: session)
        let messagesUnchanged = storedMessages == rowMessages
        // A file can go missing while its chat is open.
        let lacksFile = !liveMessages.isEmpty && !oracleChatStillExists(session)

        // NEW ▶︎ catch changes to the session‑level preferred model
        // Handle optional vs non-optional comparison properly
        let sessionModel = session.preferredAIModel ?? ""
        let modelChanged = usesPromptSelections
            ? sessionModel != promptViewModel.preferredModel
            : false

        // NEW: Chat preset change detection
        let presetChanged = usesPromptSelections
            ? session.selectedChatPresetID != promptViewModel.selectedChatPresetID
            : false

        // Compare file paths and prompt IDs as sets to ignore order
        let filePathsChanged = Set(session.selectedFilePaths) != Set(selectedFilePaths)
        let promptIDsChanged = Set(session.selectedPromptIDs) != Set(selectedPromptIDs)

        let shouldSkipChangeCheck = sessionID != currentSessionID || session.isListStub || unsavedRows[sessionID] != nil
        let nothingChanged =
            messagesUnchanged &&
            !lacksFile &&
            !filePathsChanged &&
            !promptIDsChanged &&
            !modelChanged && // ← NEW guard
            !presetChanged // ← NEW guard for preset

        /*
         		print("""
         Change Detection:
         - Message count changed: \(currentSession.messages.count != messages.count) (\(currentSession.messages.count) → \(messages.count))
         - File paths changed: \(filePathsChanged)
           - Current session files (\(currentSession.selectedFilePaths.count)): \(currentSession.selectedFilePaths)
           - New selected files (\(selectedFilePaths.count)): \(selectedFilePaths)
           - Added files: \(Set(selectedFilePaths).subtracting(Set(currentSession.selectedFilePaths)))
           - Removed files: \(Set(currentSession.selectedFilePaths).subtracting(Set(selectedFilePaths)))
         - Prompt IDs changed: \(promptIDsChanged)
         - Last message changed: \(!lastMessageUnchanged)
         - Model changed: \(modelChanged) (\(String(describing: currentSession.preferredAIModel)) → \(String(describing: promptViewModel.preferredModel)))
         - Nothing changed: \(nothingChanged)
         """)
         		*/

        if !force && !shouldSkipChangeCheck && nothingChanged {
            oracleViewModelDebugLog("autosaveChatHistory -> skipped (no meaningful changes)")
            return
        }

        // ------------------------------------------------------------------
        // 5️⃣  Capture current selections & preferred model
        // ------------------------------------------------------------------
        let sessionSelectedFilePaths = selectedFilePaths
        let sessionSelectedPromptIDs = selectedPromptIDs
        let selectedModelName = usesPromptSelections ? promptViewModel.preferredModel : session.preferredAIModel
        let selectedChatPresetId = usesPromptSelections ? promptViewModel.selectedChatPresetID : session.selectedChatPresetID

        // ------------------------------------------------------------------
        // 6️⃣  Build an updated copy of the session
        // ------------------------------------------------------------------
        var sessionCopy = session
        sessionCopy.messages = storedMessages
        if storedMessages.movesChat(from: rowMessages) {
            sessionCopy.savedAt = Date()
        }
        sessionCopy.selectedFilePaths = sessionSelectedFilePaths
        sessionCopy.selectedPromptIDs = sessionSelectedPromptIDs
        sessionCopy.preferredAIModel = selectedModelName
        sessionCopy.selectedChatPresetID = selectedChatPresetId

        saveSessionRow(sessionCopy)
    }

    /// Gives the chat's row its new state and saves it to disk.
    private func saveSessionRow(_ sessionCopy: ChatSession) {
        let sessionID = sessionCopy.id
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        // The row gets the state of the newest save when that save starts, so one that ends late can't bring back an older state.
        let saveID = UUID()
        unsavedRows[sessionID] = saveID
        sessions[index] = sessionCopy
        let generation = workspaceChatSessionLoadGeneration
        scheduleTrackedAutosave(for: sessionCopy) { [weak self] in
            guard let self else { return }
            do {
                let fileURL = try await autosaveSession(sessionCopy)
                guard generation == workspaceChatSessionLoadGeneration,
                      let idx = savedSessionIndex(sessionCopy, url: fileURL) else { return }
                sessions[idx].fileURL = fileURL
                if unsavedRows[sessionID, default: saveID] == saveID {
                    unsavedRows[sessionID] = nil
                    if !sessions[idx].messages.isEmpty {
                        sessions[idx].messageCount = nil // The file now holds these messages.
                    }
                    if sessionID != currentSessionID, !isSessionPinned(sessionID) {
                        sessions[idx] = sessions[idx].listStub()
                    }
                    unloadNonCurrentSessions()
                }
                workspaceManager.pollAndSaveState()
            } catch {
                print("Autosave failed: \(error)")
            }
        }
    }

    // MARK: - Prompt

    @MainActor
    private func sendPromptFromPromptViewModel() async {
        await startNewChatSession(name: "New Chat")

        storeTextAndSend(for: currentSessionID, promptViewModel.promptText)
        // Only copy stored prompts into Chat when the Chat preset is Manual.
        // For non-manual presets, do not push prompt selections over since the user
        // has no clear visibility into them in that context, and presets may manage
        // their own meta-instructions.
        let isManualChatPreset = promptViewModel.currentChatPreset().id == ChatPreset.BuiltIn.manual.id
        if isManualChatPreset {
            promptViewModel.selectedPromptIDsForChat = promptViewModel.selectedPromptIDs
            // Ensure chat meta-instructions reflect the copied selection
            promptViewModel.updateMetaInstructions()
        }

        // Defer focus change to avoid triggering during layout passes
        DispatchQueue.main.async { [weak self] in
            self?.focusInputField = true
        }
    }

    /// Fork copies message IDs, so the message alone can't identify the chat to change.
    @MainActor
    func removeMessage(_ messageId: UUID, from sessionID: UUID) async {
        guard messageStore[sessionID]?.contains(where: { $0.id == messageId }) == true else { return }
        // If removing the last AI message, skip partial parse,
        // because the user wants to discard it entirely:
        if let last = messageStore[sessionID]?.last, last.id == messageId, !last.isUser {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
        }
        withSessionMessages(sessionID) { msgs in
            msgs.removeAll { $0.id == messageId }
        }
        if sessionIDByMessageId[messageId] == sessionID {
            sessionIDByMessageId.removeValue(forKey: messageId)
        }

        // if no more AI messages exist, reset the current query ID:
        if runStateBySession[sessionID]?.activeQueryId == messageId {
            clearSessionStreaming(sessionID)
        }
        autosaveChatHistory(for: sessionID)
    }

    /// Edits a user message and resends the conversation from that point.
    /// If the message being edited is not the last user message, forks the chat.
    /// Returns the chat that got the edit, or nil if the edit is still pending.
    @MainActor
    func editAndResendMessage(messageId: UUID, newContent: String) async -> UUID? {
        guard !newContent.isEmpty, let session = currentSession else { return nil }
        var target = session.id
        let liveMessages = messageStore[session.id] ?? messages

        // Find the message to edit
        guard let messageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else {
            print("Error: Could not find message to edit")
            return nil
        }

        let messageToEdit = liveMessages[messageIndex]
        guard messageToEdit.isUser else {
            print("Error: Can only edit user messages")
            return nil
        }

        // A chat in a group has its own Oracle, which the settings may no longer name. Without that Oracle, the edit is
        // refused here, while the chat still has its history.
        let editedLaneModel: AIModel?
        if session.oracleGroup == nil {
            editedLaneModel = nil
        } else {
            guard let member = session.validOracleGroup?.members.first(where: { $0.chatID == session.id }),
                  case let .configured(model) = PromptViewModel.mcpOraclePlanningModelResolution(
                      rawValue: member.modelRaw,
                      isModelAvailable: promptViewModel.mcpOracleIsProviderConfigured
                  )
            else {
                print("Error: The Oracle of the edited chat is not available")
                return nil
            }
            editedLaneModel = model
        }

        let workspaceID = workspaceManager.activeWorkspaceID
        let tabID = promptViewModel.activeComposeTabID
        // Whether the window still shows the edit's workspace and tab, with this chat in front.
        func windowShows(_ chatID: UUID) -> Bool {
            currentSessionID == chatID && sessionSwitchInProgressID == nil && !workspaceManager.isSwitchingWorkspace
                && workspaceManager.activeWorkspaceID == workspaceID && promptViewModel.activeComposeTabID == tabID
        }

        // Check if there are messages after this one
        let hasSubsequentMessages = messageIndex < liveMessages.count - 1

        if hasSubsequentMessages {
            if messageIndex == 0 {
                // If editing the first message, just remove it and all subsequent messages
                // No need to fork - we're essentially restarting the chat
                let removedIds = messageStore[session.id]?.map(\.id) ?? []
                withSessionMessages(session.id) { $0.removeAll() }
                for id in removedIds {
                    sessionIDByMessageId.removeValue(forKey: id)
                }
            } else {
                // Fork to the message BEFORE the one we're editing
                // This way the forked chat will end right before the message we want to replace
                let previousMessageId = liveMessages[messageIndex - 1].id
                // Nothing may suspend between the last check and the send.
                guard let fork = await forkChatSession(
                    from: previousMessageId, in: session.id, mayShow: { windowShows(session.id) }
                ), windowShows(session.agentModeSessionID == nil ? fork : session.id) else { return nil }
                target = fork
            }
        } else {
            // Just editing the last message - remove it so we can replace it
            withSessionMessages(session.id) { msgs in
                msgs.removeAll { $0.id == messageId }
            }
            sessionIDByMessageId.removeValue(forKey: messageId)
        }

        // Send the edited message (this creates a new user message and gets AI response)
        await sendMessage(newContent, sessionID: target, editedLaneModel: editedLaneModel)
        return target
    }

    /// Returns why a prepared message can't be sent for this input, or `nil` when it can. A prepared
    /// message needs its selection and mode so the chat's metadata matches the prompt scope, and its
    /// last user entry must be the send text, either raw or as `buildAIMessage` wraps it.
    private func overrideAIMessageRejectionReason(
        _ overrideAIMessage: AIMessage,
        newUserMessage: String,
        selectionOverride: StoredSelection?,
        overrideMode: PromptViewModel.PlanActMode?
    ) -> String? {
        guard selectionOverride != nil else {
            return "selectionOverride is missing."
        }
        guard overrideMode != nil else {
            return "overrideMode is missing."
        }
        guard let lastUserMessage = overrideAIMessage.conversationMessages.last(where: { $0.role == .user })?.content,
              lastUserMessage == newUserMessage
              || lastUserMessage == PromptPackagingService.wrappingUserInstructionsIfNeeded(newUserMessage)
        else {
            return "The prepared message's last user entry is missing or does not match the current send input."
        }
        return nil
    }

    // MARK: - Main Send/Receive Flow

    private func appendQuestion(_ question: String, in sessionID: UUID, isOracleLane: Bool) {
        if isOracleLane, let index = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[index].oracleLaneOutcome = nil
        }
        let message = AIChatMessage(
            content: question,
            isUser: true,
            sequenceIndex: nextSequenceIndex(for: sessionID)
        )
        withSessionMessages(sessionID) { $0.append(message) }
        registerMessage(message.id, sessionID: sessionID)
    }

    func recordFailedTurn(in sessionID: UUID, question: String, error: String, isOracleLane: Bool) async -> UUID {
        appendQuestion(question, in: sessionID, isOracleLane: isOracleLane)
        let message = appendChatError("Error: \(error)", in: sessionID)
        clearMCPSessionUIState(for: sessionID)
        autosaveChatHistory(for: sessionID)
        if !isOracleLane {
            recordQuestionFailure(inChat: sessionID, id: message.id, message: error)
        }
        await finalisationHub.fulfil(message.id, outcome: .failed(message: message.content))
        return message.id
    }

    private func appendChatError(_ text: String, in sessionID: UUID) -> AIChatMessage {
        let message = AIChatMessage(
            content: text,
            isUser: false,
            isFinalized: true,
            sequenceIndex: nextSequenceIndex(for: sessionID)
        )
        withSessionMessages(sessionID) { $0.append(message) }
        registerMessage(message.id, sessionID: sessionID)
        return message
    }

    /// `editedLaneModel` is the Oracle of the group chat whose question was edited. It goes before the chat preset's model
    /// and the window's. Unlike `overrideModel`, it leaves the send an ordinary one, which remembers the window's chat
    /// controls.
    @MainActor
    @discardableResult
    func sendMessage(
        _ newUserMessage: String,
        sessionID: UUID? = nil,
        overrideModel: AIModel? = nil,
        editedLaneModel: AIModel? = nil,
        overrideChatPresetID: UUID? = nil,
        overrideMode: PromptViewModel.PlanActMode? = nil,
        gitInclusionOverride: GitInclusion? = nil,
        gitBaseOverride: String? = nil,
        selectionOverride: StoredSelection? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil,
        overrideAIMessage: AIMessage? = nil,
        completionPolicy: OracleResponseCompletionPolicy = .interactive,
        isOracleLane: Bool = false,
        onProgress: ((_ text: String, _ reasoning: String?) -> Void)? = nil
    ) async -> UUID? {
        guard !newUserMessage.isEmpty else { return nil }
        _ = true

        let targetSessionID: UUID
        if let sessionID {
            targetSessionID = sessionID
        } else if let currentSessionID {
            targetSessionID = currentSessionID
        } else {
            await startNewChatSession()
            guard let currentSessionID else { return nil }
            targetSessionID = currentSessionID
        }

        if overrideModel == nil {
            clearMCPSessionUIState(for: targetSessionID)
        }

        // Another send can take over the chat while this one waits for the active turn to stop, and a
        // background chat can be unloaded meanwhile. Nothing may suspend between this loop and the append.
        while isSessionStreaming(targetSessionID) || lacksSavedMessages(targetSessionID) {
            if isSessionStreaming(targetSessionID) {
                await cancelAIResponse(in: targetSessionID, skipPartialParseAndSave: false)
            } else if await !ensureSessionMessagesLoaded(targetSessionID) {
                return nil
            }
            guard isOracleLane ? !Task.isCancelled : !MCPToolCallStop.isRequested else { return nil }
        }
        guard !isStoppingForTermination, !isOracleLane || !Task.isCancelled,
              sessions.contains(where: { $0.id == targetSessionID }) else { return nil }

        let presetModel = promptViewModel.modelFromCurrentChatPreset()
        let model = overrideModel ?? editedLaneModel ?? presetModel ?? promptViewModel.preferredAIModel
        if !promptViewModel.isModelAvailable(model) {
            return await recordFailedTurn(
                in: targetSessionID,
                question: newUserMessage,
                error: "The model '\(model.displayName)' is not available. Please check that the \(model.providerType.displayName) API key is configured in Settings.",
                isOracleLane: isOracleLane
            )
        }

        appendQuestion(newUserMessage, in: targetSessionID, isOracleLane: isOracleLane)
        let conversation = buildConversationEntries(for: targetSessionID, markUnansweredQuestions: true)
        let selectedPaths = selectionOverride?.selectedPaths ?? promptViewModel.fileManager.selectedFiles.map(\.fullPath)

        let acceptedOverrideAIMessage: AIMessage?
        if let overrideAIMessage,
           let rejectionReason = overrideAIMessageRejectionReason(
               overrideAIMessage,
               newUserMessage: newUserMessage,
               selectionOverride: selectionOverride,
               overrideMode: overrideMode
           )
        {
            switch completionPolicy {
            case .contextBuilderStrict:
                // A rebuild from the chat preset would drop the prepared message's frozen review
                // context, so a strict send fails here, before anything reaches the provider.
                let rejection = "Context Builder prepared message was rejected: \(rejectionReason) "
                    + "No request was sent to the provider."
                let errorMessage = appendChatError("Error: \(rejection)", in: targetSessionID)
                clearMCPSessionUIState(for: targetSessionID)
                autosaveChatHistory(for: targetSessionID)
                if !isOracleLane {
                    recordQuestionFailure(inChat: targetSessionID, id: errorMessage.id, message: rejection)
                }
                // Chat display and the MCP reply each add their own "Error:" prefix.
                await finalisationHub.fulfil(errorMessage.id, outcome: .failed(message: rejection))
                return errorMessage.id
            case .interactive:
                print("Warning: Ignoring overrideAIMessage: \(rejectionReason) Rebuilding from the current chat preset.")
                acceptedOverrideAIMessage = nil
            }
        } else {
            acceptedOverrideAIMessage = overrideAIMessage
        }

        // Derive a string representation for storage / UI
        let modelDisplayName = model.displayName

        // Normal UI sends should remember the chat controls immediately.  Final
        // autosave can happen after the user switches compose tabs; by then
        // promptViewModel may already reflect the destination tab.
        if overrideModel == nil, selectionOverride == nil {
            refreshSessionChatControlsFromLivePromptState(for: targetSessionID)
        }

        // Create a placeholder AI response
        let aiResponseId = UUID()
        let aiPlaceholder = AIChatMessage(
            id: aiResponseId,
            content: "",
            isUser: false,
            sequenceIndex: nextSequenceIndex(for: targetSessionID),
            allowedFilePaths: selectedPaths,
            modelName: modelDisplayName
        )
        withSessionMessages(targetSessionID) { msgs in
            msgs.append(aiPlaceholder)
        }
        registerMessage(aiResponseId, sessionID: targetSessionID)
        if isOracleLane {
            oracleLaneQueryIDs.insert(aiResponseId)
        }
        completionPolicies[aiResponseId] = completionPolicy
        setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: nil)

        if currentSessionID == targetSessionID {
            updateLatestTokenCounts()
        }

        Task {
            var providerCleanupHandle: ProviderConversationCleanupHandle?
            do {
                guard canProduceResponse(queryID: aiResponseId, sessionID: targetSessionID) else {
                    throw CancellationError()
                }

                let aiMessage: AIMessage
                if let acceptedOverrideAIMessage {
                    aiMessage = acceptedOverrideAIMessage
                } else {
                    // Build override context from the specified chat preset or current one
                    let chatPreset: ChatPreset = if let presetID = overrideChatPresetID,
                                                    let overridePreset = ChatPresetManager.shared.preset(with: presetID)
                    {
                        overridePreset
                    } else {
                        promptViewModel.currentChatPreset()
                    }
                    let overrideContext = promptViewModel.resolvedPromptContext(from: chatPreset)

                    aiMessage = await promptViewModel.packagePrompt(
                        conversation: conversation,
                        overrideModel: model,
                        overridePromptConfig: overrideContext,
                        overrideChatPreset: chatPreset,
                        overrideMode: overrideMode,
                        gitInclusionOverride: gitInclusionOverride,
                        gitBaseOverride: gitBaseOverride,
                        selectionOverride: selectionOverride,
                        lookupContextOverride: lookupContextOverride,
                        reviewGitContextOverride: reviewGitContextOverride
                    )
                }
                #if DEBUG
                    await oracleTurnObserverForTesting?(aiResponseId, .promptPackaged)
                #endif
                guard canProduceResponse(queryID: aiResponseId, sessionID: targetSessionID) else {
                    throw CancellationError()
                }
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordSubmission(aiMessage)
                    let (streamID, stream) = if let transportOverride =
                        oraclePostPackagingTransportOverrideForTesting
                    {
                        try await transportOverride(aiMessage, model)
                    } else {
                        try await aiQueriesService.sendPrompt(aiMessage, model: model)
                    }
                #else
                    let (streamID, stream) = try await aiQueriesService.sendPrompt(
                        aiMessage,
                        model: model
                    )
                #endif

                // Nothing may suspend between this check and the registration, or a turn replaced in
                // between would register its stream over the replacement.
                guard canProduceResponse(queryID: aiResponseId, sessionID: targetSessionID) else {
                    await aiQueriesService.cancelStream(id: streamID)
                    throw CancellationError()
                }
                streamIDsByQueryId[aiResponseId] = streamID
                setSessionStreaming(targetSessionID, queryId: aiResponseId, streamId: streamID)

                var partialBuffer = ""
                var reasoningBuffer = ""
                var latestTokenInfo = ChatTokenInfo()
                var incompleteProviderReason: String?
                var didFinalize = false

                for try await output in stream {
                    let activityKind = Self.lifecycleActivityKind(for: output)
                    if output.isTransportActivity {
                        await MainActor.run {
                            if activityKind != nil {
                                self.recordObservedStreamActivity(for: aiResponseId, at: Date())
                            }
                            guard output.startsReasoning,
                                  self.ownsActiveResponse(queryID: aiResponseId, sessionID: targetSessionID) else { return }
                            self.withSessionMessages(targetSessionID) { msgs in
                                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                    msgs[idx].startReasoning()
                                }
                            }
                        }
                        continue
                    }

                    let delta = output.text
                    let reasoningDelta = output.reasoning
                    let tokenInfo = output.tokens
                    if tokenInfo.promptTokens != nil || tokenInfo.completionTokens != nil || tokenInfo.cost != nil {
                        latestTokenInfo = tokenInfo
                    }
                    let isStreamFinalized = output.isFinal
                    if case let .incomplete(reason) = output.terminalOutcome {
                        incompleteProviderReason = reason
                    }
                    if let cleanupHandle = output.cleanupHandle {
                        providerCleanupHandle = cleanupHandle
                    }

                    partialBuffer += delta
                    reasoningBuffer += reasoningDelta ?? ""
                    reasoningBuffer = ReasoningTextFormatter.normalize(reasoningBuffer)

                    // A chunk that was already on its way can't change an answer that a stop has saved.
                    await MainActor.run {
                        guard self.ownsActiveResponse(queryID: aiResponseId, sessionID: targetSessionID) else { return }
                        let sawText = !delta.isEmpty
                        let sawReasoning = !(reasoningDelta?.isEmpty ?? true)
                        let now = Date()
                        if activityKind != nil {
                            self.recordObservedStreamActivity(for: aiResponseId, at: now)
                        }
                        if sawText {
                            self.hasSeenNonReasoningText.insert(aiResponseId)
                            self.lastTextStreamActivityAt[aiResponseId] = now
                        }
                        // Increment tick to force popover UI refresh when reasoning updates
                        if sawReasoning {
                            self.reasoningUpdateTick += 1
                        }

                        self.withSessionMessages(targetSessionID) { msgs in
                            if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                msgs[idx].updateContent(partialBuffer)
                                msgs[idx].updateReasoningContent(reasoningBuffer)
                            }
                        }
                        onProgress?(partialBuffer, reasoningBuffer.isEmpty ? nil : reasoningBuffer)
                    }

                    if isStreamFinalized {
                        didFinalize = true

                        // Store token counts and cost when stream is finalized
                        await MainActor.run {
                            guard self.ownsActiveResponse(queryID: aiResponseId, sessionID: targetSessionID) else { return }
                            self.withSessionMessages(targetSessionID) { msgs in
                                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                    msgs[idx].updateTokenInfo(tokenInfo)
                                }
                            }
                            if self.currentSessionID == targetSessionID {
                                self.updateLatestTokenCounts()
                            }
                        }

                        await MainActor.run {
                            self.providerStopSeen.insert(aiResponseId)
                            self.emitMessageLifecycleActivity(.providerStopObserved, for: aiResponseId)
                            self.cancelStreamInactivityWatchdog(for: aiResponseId)
                        }

                        Task {
                            await self.finalizeAIResponse(
                                aiResponseId: aiResponseId,
                                sessionID: targetSessionID,
                                partialBuffer: partialBuffer,
                                outcome: .providerCompleted
                            )
                            await self.cleanupOracleProviderConversation(providerCleanupHandle, model: model)
                        }
                    }
                }

                if !didFinalize {
                    await MainActor.run {
                        self.cancelStreamInactivityWatchdog(for: aiResponseId)
                    }
                    await MainActor.run {
                        guard self.ownsActiveResponse(queryID: aiResponseId, sessionID: targetSessionID) else { return }
                        self.withSessionMessages(targetSessionID) { msgs in
                            if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                                msgs[idx].updateTokenInfo(latestTokenInfo)
                            }
                        }
                        if self.currentSessionID == targetSessionID {
                            self.updateLatestTokenCounts()
                        }
                    }
                    let outcome: OracleMessageFinalizationOutcome = if let incompleteProviderReason {
                        .providerTerminatedIncomplete(reason: incompleteProviderReason)
                    } else {
                        .streamEndedWithoutProviderCompletion
                    }
                    Task {
                        await self.finalizeAIResponse(
                            aiResponseId: aiResponseId,
                            sessionID: targetSessionID,
                            partialBuffer: partialBuffer,
                            outcome: outcome
                        )
                        #if DEBUG
                            await self.oracleTurnObserverForTesting?(aiResponseId, .completionHandlerReturned)
                        #endif
                        await self.cleanupOracleProviderConversation(providerCleanupHandle, model: model)
                    }
                }
            } catch {
                #if DEBUG
                    OracleReviewPackagingDiagnostics.recordFailure(error)
                #endif
                Task {
                    await handleSendMessageError(error, aiResponseId: aiResponseId, sessionID: targetSessionID)
                    #if DEBUG
                        await self.oracleTurnObserverForTesting?(aiResponseId, .completionHandlerReturned)
                    #endif
                    await self.cleanupOracleProviderConversation(providerCleanupHandle, model: model)
                }
            }
        }
        return aiResponseId
    }

    func cleanupOracleProviderConversation(
        _ handle: ProviderConversationCleanupHandle?,
        model: AIModel
    ) async {
        guard let handle else { return }
        let outcome = await aiQueriesService.cleanupProviderConversation(handle: handle, model: model, action: .delete)
        #if DEBUG
            print("[OracleViewModel] provider conversation cleanup action=delete provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    // MARK: - Finalise an AI response

    private func finalizeAIResponse(
        aiResponseId: UUID,
        sessionID: UUID,
        partialBuffer: String,
        outcome: OracleMessageFinalizationOutcome
    ) async {
        guard canProduceResponse(queryID: aiResponseId, sessionID: sessionID) else {
            await retireReplacedResponse(aiResponseId)
            return
        }
        // Single-flight finalisation: provider stop, watchdogs, and cancellation can
        // all race to finalize the same message.
        if finalizingAIResponses.contains(aiResponseId) {
            return
        }
        if messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?.isFinalized == true {
            return
        }
        finalizingAIResponses.insert(aiResponseId)
        emitMessageLifecycleActivity(.finalizationStarted, for: aiResponseId)
        defer { finalizingAIResponses.remove(aiResponseId) }

        // Everything from the ownership check to the publication in step 5 runs without suspending,
        // so another turn can't take over the chat before this one has cleared it.

        // Cancel any watchdog to prevent duplicate finalization
        clearTurnTracking(for: aiResponseId)

        // 1️⃣ Snapshot the final assistant text
        var finalContent = messageStore[sessionID]?.first(where: { $0.id == aiResponseId })?
            .content ?? partialBuffer
        let outcome = outcome == .providerCompleted && ToolRequestReply.isWholeReply(finalContent) ? .toolRequestOnly : outcome
        let error: OracleContextBuilderCompletionError? = switch outcome {
        case let .providerTerminatedIncomplete(reason): .providerTerminatedIncomplete(reason: reason)
        case .toolRequestOnly: .toolRequestOnly
        default: nil
        }
        if let error {
            finalContent += "\n\n--\nError:\n\(error.localizedDescription)"
            withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].updateContent(finalContent)
                }
            }
        }

        // 2️⃣ Process final display content before toggling the finished flags that external tools poll for.
        processAIResponse(finalContent, forQueryId: aiResponseId, sessionID: sessionID)

        // 3️⃣ Now – and only now – mark the message / chat turn as complete.
        withSessionMessages(sessionID) { msgs in
            if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                msgs[idx].setIsFinalized(true)
            }
        }
        clearSessionStreaming(sessionID)

        // Clear MCP model info after response completes
        clearMCPSessionUIState(for: sessionID)

        if !oracleLaneQueryIDs.contains(aiResponseId) {
            let sessionName = sessions.first(where: { $0.id == sessionID })?.name
            NotificationService.shared.notifyChatComplete(chatName: sessionName, fallbackToDockBounce: true)
        }

        // 4️⃣ Persist the fully‑processed session state
        // When finalizing after a delegate‑edit retry, force autosave so XML results persist
        // even if the assistant message text hasn't changed (avoids "no meaningful changes" skip).
        let shouldForceAutosave = (activeRetryTask != nil)
        autosaveChatHistory(for: sessionID, force: shouldForceAutosave)

        // 5️⃣ Notify observers and any waiters that this message is finalised
        emitMessageLifecycleActivity(.finalizationCompleted, for: aiResponseId)
        await concludeFinalisation(aiResponseId, outcome: outcome)
    }

    private func concludeFinalisation(
        _ id: UUID,
        outcome: OracleMessageFinalizationOutcome
    ) async {
        // Written before the first suspension, so the failure can't land on a question that starts meanwhile.
        if !oracleLaneQueryIDs.contains(id), let message = Self.failureMessage(for: outcome) {
            recordQuestionFailure(inChat: sessionIDByMessageId[id], id: id, message: message)
        }
        oracleLaneQueryIDs.remove(id)
        completionPolicies.removeValue(forKey: id)
        await finalisationHub.fulfil(id, outcome: outcome)
    }

    /// `.streamEndedWithoutProviderCompletion` is how some providers end an answer, so it isn't a failure here.
    private static func failureMessage(for outcome: OracleMessageFinalizationOutcome) -> String? {
        switch outcome {
        case let .failed(message):
            message
        case let .providerTerminatedIncomplete(reason):
            OracleContextBuilderCompletionError.providerTerminatedIncomplete(reason: reason).localizedDescription
        case .toolRequestOnly:
            OracleContextBuilderCompletionError.toolRequestOnly.localizedDescription
        case .interactiveWatchdog:
            OracleContextBuilderCompletionError.interactiveWatchdogFinalization.localizedDescription
        case .providerCompleted, .streamEndedWithoutProviderCompletion, .cancelled:
            nil
        }
    }

    private func clearTurnTracking(for queryID: UUID) {
        cancelFinalizationWatchdog(for: queryID)
        clearStreamActivityTracking(for: queryID)
        streamIDsByQueryId.removeValue(forKey: queryID)
    }

    private func retireReplacedResponse(_ queryID: UUID) async {
        clearTurnTracking(for: queryID)
        // Deletion and workspace reload can each leave a caller waiting, and a remaining entry marks that case.
        guard completionPolicies[queryID] != nil else { return }
        await concludeFinalisation(queryID, outcome: .cancelled)
    }

    // MARK: - Error Handling

    @MainActor
    private func handleSendMessageError(_ error: Error, aiResponseId: UUID, sessionID: UUID) async {
        guard canProduceResponse(queryID: aiResponseId, sessionID: sessionID) else {
            await retireReplacedResponse(aiResponseId)
            return
        }

        // Clear MCP model info on error
        clearMCPSessionUIState(for: sessionID)

        clearTurnTracking(for: aiResponseId)

        if error is CancellationError {
            emitMessageLifecycleActivity(.streamCancelled, for: aiResponseId)
            print("AI response was cancelled.")
            guard let index = messageStore[sessionID]?.firstIndex(where: { $0.id == aiResponseId }) else {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, outcome: .cancelled)
                return
            }

            if messageStore[sessionID]?[index].isFinalized == true {
                clearSessionStreaming(sessionID)
                await concludeFinalisation(aiResponseId, outcome: .cancelled)
                return
            }

            let finalContent = messageStore[sessionID]?[index].content ?? ""
            if finalContent.isEmpty {
                // Publish before removing the placeholder. In the other order, a caller that starts
                // waiting in between finds neither the message nor an outcome.
                await concludeFinalisation(aiResponseId, outcome: .cancelled)
                // A stop or a replacing send that ran during the publication does the rest of this itself.
                guard ownsActiveResponse(queryID: aiResponseId, sessionID: sessionID) else { return }
                withSessionMessages(sessionID) { msgs in
                    if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                        msgs.remove(at: idx)
                    }
                }
                purgeMessageCaches(for: aiResponseId)
                clearSessionStreaming(sessionID)
                autosaveChatHistory(for: sessionID)
                return
            }

            await finalizeAIResponse(
                aiResponseId: aiResponseId,
                sessionID: sessionID,
                partialBuffer: finalContent,
                outcome: .cancelled
            )
            return
        }

        emitMessageLifecycleActivity(.streamFailed, for: aiResponseId)

        // Pass token count to error message handler for non-cancellation errors
        let tokenCount = promptViewModel.totalTokenCount
        let errorMessage = userFriendlyErrorMessage(for: error, tokenCount: tokenCount)
        if messageStore[sessionID]?.contains(where: { $0.id == aiResponseId }) == true {
            let appendedErrorBlock = "\n\n--\nError:\n\(errorMessage)"
            withSessionMessages(sessionID) { msgs in
                if let idx = msgs.firstIndex(where: { $0.id == aiResponseId }) {
                    msgs[idx].appendContent(appendedErrorBlock)
                    msgs[idx].setIsFinalized(true)
                }
            }
        } else {
            _ = appendChatError(errorMessage, in: sessionID)
        }
        autosaveChatHistory(for: sessionID)

        clearSessionStreaming(sessionID)
        await concludeFinalisation(
            aiResponseId,
            outcome: .failed(message: errorMessage)
        )
    }

    // MARK: - Conversation Entries Helper

    /// Builds conversation entries from raw user and assistant text.
    @MainActor
    private func buildConversationEntries(for sessionID: UUID, markUnansweredQuestions: Bool = false) -> [ConversationEntry] {
        guard let sessionMessages = messageStore[sessionID] else { return [] }
        var entries: [ConversationEntry] = []
        entries.reserveCapacity(sessionMessages.count)

        for message in sessionMessages {
            // Stopping before any text arrives removes the reply. Keep the question for follow-ups
            // without leaving it open for the model to answer alongside the next one.
            if markUnansweredQuestions, message.isUser, entries.last?.role == .user {
                entries.append(ConversationEntry(
                    role: .assistant,
                    content: "(This request was stopped before it was answered. Don't answer it unless a later message asks for it.)"
                ))
            }
            entries.append(ConversationEntry(role: message.isUser ? .user : .assistant, content: message.content))
        }
        return entries
    }

    private func userFriendlyErrorMessage(for error: Error, tokenCount: Int = 0) -> String {
        guard let err = error as NSError?, err.domain == NSURLErrorDomain else {
            // Check if this is an OpenAI request too large error
            if let openAIError = error as? CustomOpenAIProviderError {
                switch openAIError {
                case .requestTooLarge:
                    var message = "Request too large. The model has strict token limits and the provided request exceeds them."
                    if tokenCount > 0 {
                        message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                        message += "\nTip: Try deselecting some files to reduce the context size."
                    }
                    return message
                default:
                    // Check if it's the vague "no additional details" error
                    let errorString = error.asFriendlyString()
                    if errorString.contains("no additional details") {
                        var message = "OpenAI error: Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                        if tokenCount > 0 {
                            message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                            message += "\nTip: Try deselecting some files to reduce the context size."
                        }
                        return message
                    }
                    return errorString
                }
            }

            // Also check for the generic error string case
            let errorString = error.asFriendlyString()
            if errorString.contains("no additional details") {
                var message = "Request failed. This often occurs when the request is too large or there are insufficient credits on your account."
                if tokenCount > 0 {
                    message += "\n\nCurrent request size: ~\(tokenCount.formatted()) tokens"
                    message += "\nTip: Try deselecting some files to reduce the context size."
                }
                return message
            }

            return errorString
        }
        switch err.code {
        case NSURLErrorTimedOut:
            return "The request timed out. Please check your internet connection and try again."
        case NSURLErrorCannotConnectToHost:
            return "Unable to connect to the server. Please try again later."
        case NSURLErrorNetworkConnectionLost:
            return "The network connection was lost. Please check your internet connection and try again."
        case NSURLErrorNotConnectedToInternet:
            return "No internet connection. Please check your network settings and try again."
        case NSURLErrorSecureConnectionFailed:
            return "Secure connection failed."
        default:
            return "\(error.asFriendlyString())"
        }
    }

    // MARK: - Resend, Clear

    @MainActor
    func resendLastMessage() {
        guard let sessionID = currentSessionID, !isSessionStreaming(sessionID), let lastUserMessageIndex = messages.lastIndex(where: { $0.isUser }) else { return }

        let lastUserContent = messages[lastUserMessageIndex].content
        let removedIds = messages[lastUserMessageIndex ..< messages.endIndex].map(\.id)
        withSessionMessages(sessionID) { msgs in
            msgs.removeSubrange(lastUserMessageIndex ..< msgs.endIndex)
        }
        for id in removedIds {
            sessionIDByMessageId.removeValue(forKey: id)
        }
        Task { [weak self] in
            await self?.sendMessage(lastUserContent)
        }
    }

    @MainActor
    func clearChat() async {
        if messages.isEmpty {
            return
        }
        if let sessionID = currentSessionID {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: true)
        }
        if let session = currentSession {
            await deleteSession(session)
            return
        }
        dropMessagesSafely()
        currentQueryId = nil
        isNewChat = true
    }

    func cancelReponseForUI() {
        Task { [weak self] in
            guard let self, let sessionID = currentSessionID else { return }
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
        }
    }

    /// Cancel an active headless (plan/question) stream for a specific tab.
    /// Called by ContextBuilderAgentViewModel when user cancels background plan generation.
    @MainActor
    func cancelHeadlessStream(forTabID tabID: UUID) async {
        await headlessRuntime.cancelStream(for: tabID)
    }

    /// Cancels the session's stream only while `queryID` is still its active query, so a turn the
    /// user started afterwards is left alone.
    @MainActor
    func cancelStreaming(in sessionID: UUID, ifActiveQueryIs queryID: UUID) async {
        guard runStateBySession[sessionID]?.activeQueryId == queryID else { return }
        await cancelStreaming(in: sessionID)
    }

    @MainActor
    func cancelStreaming(in sessionID: UUID) async {
        await cancelAIResponse(in: sessionID, skipPartialParseAndSave: false)
    }

    // MARK: - Tab Close Cleanup

    /// Called before compose tabs are closed. Cancels all running streams for those tabs.
    @MainActor
    private func handleComposeTabsWillClose(_ tabIDs: Set<UUID>) async {
        var targets: Set<UUID> = []
        for tabID in tabIDs {
            if headlessRuntime.hasActiveStream(for: tabID) {
                await cancelHeadlessStream(forTabID: tabID)
            }

            // A wait can let a new chat start in this tab or a follow-up start in an earlier one.
            targets.formUnion(sessions(forTabID: tabID).map(\.id))
            await cancelSessionStreams(in: targets)
        }
        for tabID in tabIDs {
            ephemeralDrafts.removeValue(forKey: tabID)
            runsToldOfAnEarlierChat[tabID] = nil
        }
    }

    @MainActor
    func cancelAIResponse(in sessionID: UUID, skipPartialParseAndSave: Bool = false) async {
        // Cancel the active retry task if it exists
        activeRetryTask?.cancel()
        activeRetryTask = nil

        let state = runStateBySession[sessionID]
        // Revoke ownership before deletion can trigger a provider callback that saves the chat again.
        if skipPartialParseAndSave || state?.activeQueryId == nil {
            clearSessionStreaming(sessionID)
            clearMCPSessionUIState(for: sessionID)
        }
        guard let queryId = state?.activeQueryId else { return }

        if let streamId = state?.activeStreamId ?? streamIDsByQueryId[queryId] {
            await aiQueriesService.cancelStream(id: streamId)
            #if DEBUG
                await oracleTurnObserverForTesting?(queryId, .providerStopReturned)
            #endif
        }

        // A destructive stop gave up ownership before awaiting the provider, and a normal stop may have lost it
        // during that wait. Going on could reprocess a finished answer or save a replacement's placeholder.
        guard ownsActiveResponse(queryID: queryId, sessionID: sessionID) else {
            await retireReplacedResponse(queryId)
            return
        }

        let finalContent = messageStore[sessionID]?.first(where: { $0.id == queryId && !$0.isUser })?.content
        let isEmpty = finalContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        if isEmpty {
            // A new send must still see this turn and remove its placeholder before adding another.
            await concludeFinalisation(queryId, outcome: .cancelled)
            #if DEBUG
                await oracleTurnObserverForTesting?(queryId, .emptyCancellationPublished)
            #endif
            guard ownsActiveResponse(queryID: queryId, sessionID: sessionID) else { return }
        }

        clearSessionStreaming(sessionID)
        clearMCPSessionUIState(for: sessionID)
        clearTurnTracking(for: queryId)

        guard let finalContent else { return }
        if isEmpty {
            withSessionMessages(sessionID) { msgs in
                if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                    msgs.remove(at: index)
                }
            }
            purgeMessageCaches(for: queryId)
            autosaveChatHistory(for: sessionID)
            return
        }

        withSessionMessages(sessionID) { msgs in
            if let index = msgs.firstIndex(where: { $0.id == queryId && !$0.isUser }) {
                msgs[index].setIsFinalized(true)
            }
        }
        processAIResponse(finalContent, forQueryId: queryId, sessionID: sessionID)
        autosaveChatHistory(for: sessionID)

        // Notify any waiters that this message is finalised (cancelled)
        await concludeFinalisation(queryId, outcome: .cancelled)
    }

    @MainActor
    func cancelAllActiveSessionStreams(skipPartialParseAndSave: Bool = false) async {
        await cancelSessionStreams(in: streamingSessions, skipPartialParseAndSave: skipPartialParseAndSave)
    }

    /// Stops every answer in this window the way Stop does, which saves the question and the part that had arrived.
    /// Then waits until the providers' processes have ended and the chats are saved. At `limit` the window can finish closing.
    func stopAnswersForTermination(limit: Duration = .seconds(2)) async {
        isStoppingForTermination = true
        let deadline = ContinuousClock.now.advanced(by: limit)
        await cancelAllActiveSessionStreams()
        await aiQueriesService.beginShutdown()
        while true {
            let isProviderRunning = await aiQueriesService.hasLiveStreams
            let groups = answeringOracleLanes.count
            let saves = autosaveTasksByWorkspaceID.values.map(\.count).reduce(0, +)
            guard isProviderRunning || groups + saves > 0 else { return }
            guard ContinuousClock.now < deadline else {
                Logger(subsystem: "com.repoprompt.chat", category: "OracleQuit").warning(
                    "Closing the window before every Oracle has stopped. Provider still running: \(isProviderRunning). Groups not saved: \(groups). Chat saves left: \(saves)."
                )
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func cancelSessionStreams(in targets: Set<UUID>, skipPartialParseAndSave: Bool = false) async {
        while let sessionID = streamingSessions.first(where: targets.contains) {
            await cancelAIResponse(in: sessionID, skipPartialParseAndSave: skipPartialParseAndSave)
        }
    }

    nonisolated static func parseSingleRawMessage(_ stored: StoredMessage) -> AIChatMessage {
        var message = AIChatMessage(
            id: stored.id,
            content: stored.rawText,
            isUser: stored.isUser,
            isFinalized: true,
            sequenceIndex: stored.sequenceIndex,
            allowedFilePaths: stored.allowedFilePaths ?? [],
            modelName: stored.modelName,
            timestamp: stored.timestamp
        )

        let tokenInfo = ChatTokenInfo(
            promptTokens: stored.promptTokens,
            completionTokens: stored.completionTokens,
            cost: stored.cost
        )
        message.updateTokenInfo(tokenInfo)
        return message
    }

    // MARK: - Finalise an AI response

    private func processAIResponse(
        _ finalContent: String,
        forQueryId queryId: UUID,
        sessionID: UUID
    ) {
        var mutableContent = finalContent

        // 1️⃣ Optional <chatName …/> extraction.
        if let extractedName = ChatNameExtractor
            .extractAndRemove(from: &mutableContent)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !extractedName.isEmpty,
           let index = sessions.firstIndex(where: { $0.id == sessionID }),
           sessions[index].name == "New Chat"
        {
            sessions[index].name = extractedName
        }
        if let session = sessions.first(where: { $0.id == sessionID }),
           let tabID = session.composeTabID,
           !oracleLaneQueryIDs.contains(queryId) || session.oracleGroup?.members.first?.chatID == sessionID
        {
            promptViewModel.renameComposeTab(tabID, to: session.name, onlyIfDefaultName: true)
        }

        withSessionMessages(sessionID) { msgs in
            if let msgIdx = msgs.firstIndex(where: { $0.id == queryId }) {
                msgs[msgIdx].updateContent(mutableContent)
            }
        }
    }

    @MainActor
    func parseAndMergeChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported merge request for message \(messageId).")
    }

    @MainActor
    func restoreChanges(forMessageId messageId: UUID) async {
        print("Ignoring unsupported restore request for message \(messageId).")
    }

    // MARK: - Rename Session

    @MainActor
    func renameSession(id: UUID, newName: String) {
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            print("Cannot rename session to an empty name.")
            return
        }
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            print("Session \(id) not found for renaming.")
            return
        }

        sessions[index].name = newName

        scheduleTrackedAutosave(for: sessions[index]) { [weak self, session = sessions[index]] in
            do {
                try await self?.autosaveSession(session, onlyDetails: true)
            } catch {
                print("Error saving renamed session: \(error)")
            }
        }
    }

    // MARK: - Utilities

    func getChatMessage(withId id: UUID) -> AIChatMessage? {
        if let sessionID = sessionIDByMessageId[id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages.first { $0.id == id }
        }
        return messages.first { $0.id == id }
    }

    @MainActor
    func updateMessage(withId id: UUID, _ mutate: (inout AIChatMessage) -> Void) {
        guard let sessionID = sessionIDByMessageId[id] else { return }
        withSessionMessages(sessionID) { msgs in
            if let idx = msgs.firstIndex(where: { $0.id == id }) {
                mutate(&msgs[idx])
            }
        }
    }

    func isLatestMessage(_ message: AIChatMessage) -> Bool {
        let visibleMessages = visibleMessages(containing: message)
        return visibleMessages.last?.id == message.id
    }

    private func visibleMessages(containing message: AIChatMessage) -> [AIChatMessage] {
        if let sessionID = sessionIDByMessageId[message.id],
           let sessionMessages = messageStore[sessionID]
        {
            return sessionMessages
        }
        return messages
    }

    private func packageConversationHistory() -> String {
        var history = "<conversation_history>\n"
        if let session = currentSession, session.name != "New Chat", !session.name.isEmpty {
            history += "<chatName=\"\(session.name)\"/>\n"
        }
        for i in 0 ..< (messages.count - 1) {
            let msg = messages[i]
            if msg.isUser {
                history += "{user message: \(msg.content)}\n"
            } else {
                history += "{AI response: \(msg.content)}\n"
            }
        }
        history += "</conversation_history>"
        print(history)
        return history
    }

    /// Fork copies message IDs, so the message alone can't identify the chat. The popover only shows the text.
    func bindingForReasoningContent(of messageID: UUID, in sessionID: UUID) -> Binding<String> {
        Binding(
            get: { self.messageStore[sessionID]?.first { $0.id == messageID }?.reasoningContent ?? "" },
            set: { _ in }
        )
    }

    @MainActor
    func restoreFileSelection(from message: AIChatMessage) async {
        let paths = message.allowedFilePaths
        guard !paths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: paths,
            allowEmpty: false,
            clear: true
        )
    }

    func storeTextAndSend(for sessionId: UUID?, _ text: String) {
        storeDraftText(for: sessionId, text)
        programmaticSetText.send(text)
    }

    /// Programmatically set the input text via the PassthroughSubject
    func programmaticallySetText(_ newText: String) {
        programmaticSetText.send(newText)
    }

    /// Store draft text for a specific session
    func storeDraftText(for sessionId: UUID?, _ text: String) {
        guard let sid = sessionId else { return }
        ephemeralDrafts[sid] = text
        inputText = text
    }

    /// Retrieve draft text for a specific session
    func retrieveDraftText(for sessionId: UUID?) -> String {
        guard let sid = sessionId else { return "" }
        return ephemeralDrafts[sid] ?? ""
    }

    // ------------------------------------------------------------------
    // MARK: – File-selection helpers (used by file-list popover)

    /// ------------------------------------------------------------------
    /// Adds every stored path from the given assistant message to the
    /// current selection *without* clearing existing selections.
    @MainActor
    func addFileSelection(from message: AIChatMessage) async {
        guard !message.allowedFilePaths.isEmpty else { return }
        await promptViewModel.fileManager.selectFiles(
            withPaths: message.allowedFilePaths,
            allowEmpty: false,
            clear: false // ← additive
        )
    }

    /// Toggles a single path on or off in the current file-tree selection.
    @MainActor
    func toggleFileSelection(path: String, select: Bool) async {
        if select {
            promptViewModel.fileManager.selectPath(path, kind: .file)
        } else {
            promptViewModel.fileManager.deselectPath(path, kind: .file)
        }
    }

    /// Returns `true` when the given relative path is currently selected in the file tree.
    @MainActor
    func isFileSelected(_ path: String) -> Bool {
        promptViewModel.fileManager.isFileSelected(path)
    }
}
