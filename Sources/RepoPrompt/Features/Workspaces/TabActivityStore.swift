import Foundation

/// What Context Builder and the Oracle do in one tab of one workspace, for the tab list and the switcher.
///
/// Running work is copied from the values that decide it, the tab's claim and the Oracle's answering chats, so an
/// end that is skipped can't leave the wheel on. Only failures are events.
struct TabActivity: Equatable {
    struct Builder: Equatable {
        let claimID: UUID
        let startedAt: Date
        /// When the answer's chat came to exist. It stays until the claim ends.
        let answerStartedAt: Date?
        /// False for a run started from the Context Builder tab.
        let canStop: Bool
    }

    struct Failure: Equatable {
        /// The claim or the query that failed.
        let id: UUID
        let message: String
        let at: Date
        /// The chat's short ID, as in `ContextBuilderGeneratedAnswerRoute`.
        let chatID: String?
        var isUnseen: Bool
    }

    enum Kind {
        case builder
        case oracle
    }

    enum Signal: Equatable {
        case builder(since: Date)
        case oracle(since: Date)

        var since: Date {
            switch self {
            case let .builder(since), let .oracle(since): since
            }
        }

        var workName: String {
            switch self {
            case .builder: "Context Builder"
            case .oracle: "Oracle"
            }
        }

        var symbolName: String {
            switch self {
            case .builder: "sparkles"
            case .oracle: "brain"
            }
        }
    }

    var builder: Builder?
    /// Start of each answering question, by query ID.
    var questions: [UUID: Date] = [:]
    var builderFailure: Failure?
    var oracleFailure: Failure?
    /// The last answer Context Builder finished in the tab.
    var builderAnswer: ContextBuilderGeneratedAnswerRoute?

    /// The Oracle's minutes count from the handover, so the row and the Oracle pill show the same number.
    var oracleStartedAt: Date? {
        (questions.values + [builder?.answerStartedAt].compactMap(\.self)).min()
    }

    var signal: Signal? {
        if let builder, builder.answerStartedAt == nil {
            return .builder(since: builder.startedAt)
        }
        return oracleStartedAt.map { .oracle(since: $0) }
    }

    /// The time of the newest unseen failure.
    var unseenFailureAt: Date? {
        [builderFailure, oracleFailure].compactMap { $0?.isUnseen == true ? $0?.at : nil }.max()
    }

    var hasUnseenFailure: Bool {
        unseenFailureAt != nil
    }
}

/// How a row and the switcher show a tab: the agent's own state combined with the tab's activity.
struct TabActivityRowState: Equatable {
    let runState: AgentSessionRunState
    let attention: AgentSessionRunState?
    let signal: TabActivity.Signal?

    /// The wheel turns while the agent runs or there is a signal. Attention is the agent's waiting state, then an
    /// unseen failure, then the agent's other attention, so the agent's next state can't hide a failure.
    static func combine(
        agentRunState: AgentSessionRunState,
        agentAttention: AgentSessionRunState?,
        activity: TabActivity?
    ) -> Self {
        let signal = activity?.signal
        let attention: AgentSessionRunState? = if agentRunState.isWaiting || agentAttention?.isWaiting == true {
            agentAttention
        } else if activity?.hasUnseenFailure == true {
            .failed
        } else {
            agentAttention
        }
        return Self(runState: signal == nil ? agentRunState : .running, attention: attention, signal: signal)
    }
}

private extension AgentSessionRunState {
    var isWaiting: Bool {
        switch self {
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: true
        case .idle, .running, .completed, .cancelled, .failed: false
        }
    }
}

/// One window's tab activity. Entries are keyed by workspace and tab, because a workspace and its copy share tab IDs.
/// Nothing is saved.
@MainActor
final class TabActivityStore: ObservableObject {
    typealias Key = WorkspaceSelectionIdentity

    /// A tab's entry stays from the first work in the tab until the tab closes, also while it holds nothing, so an entry
    /// means that Context Builder or an Oracle has worked in the tab since the app started.
    @Published private(set) var entries: [Key: TabActivity] = [:]

    func activity(for key: Key) -> TabActivity? {
        entries[key]
    }

    /// Tabs of the workspace that are listed without an agent session, whether they are open or not.
    func tabsWithSignalOrUnseenFailure(in workspaceID: UUID?) -> Set<UUID> {
        tabs(in: workspaceID) { $0.signal != nil || $0.hasUnseenFailure }
    }

    func tabsWithUnseenFailure(in workspaceID: UUID?) -> Set<UUID> {
        tabs(in: workspaceID, where: \.hasUnseenFailure)
    }

    var tabsWithQuestions: Set<UUID> {
        Set(entries.filter { !$0.value.questions.isEmpty }.map(\.key.tabID))
    }

    /// Copies the claim that holds `tabID`. A tab has at most one claim per window, so the tab's other entries lose
    /// theirs. A new claim clears the tab's Builder failure. The handover to the Oracle clears its Oracle failure, once,
    /// because the same claim is published again and must not clear a failure recorded since.
    func setBuilder(_ builder: TabActivity.Builder?, workspaceID: UUID?, tabID: UUID) {
        update { entries in
            for key in entries.keys where key.tabID == tabID && key.workspaceID != workspaceID {
                entries[key]?.builder = nil
            }
            guard let builder, let workspaceID else { return }
            let key = Key(workspaceID: workspaceID, tabID: tabID)
            var entry = entries[key] ?? TabActivity()
            if entry.builder?.claimID != builder.claimID, entry.builderFailure?.id != builder.claimID {
                entry.builderFailure = nil
            }
            if builder.answerStartedAt != nil,
               entry.builder?.claimID != builder.claimID || entry.builder?.answerStartedAt == nil
            {
                entry.oracleFailure = nil
            }
            entry.builder = builder
            entries[key] = entry
        }
    }

    /// Replaces every tab's answering questions. A query that wasn't answering before clears its tab's Oracle
    /// failure, and a known query keeps the start it had.
    func setQuestions(_ questions: [Key: [UUID: Date]]) {
        update { entries in
            for key in Set(entries.keys).union(questions.keys) {
                var entry = entries[key] ?? TabActivity()
                let answering = questions[key] ?? [:]
                if answering.keys.contains(where: { entry.questions[$0] == nil }) {
                    entry.oracleFailure = nil
                }
                entry.questions = answering.reduce(into: [:]) { result, question in
                    result[question.key] = entry.questions[question.key] ?? question.value
                }
                entries[key] = entry
            }
        }
    }

    func recordFailure(
        _ kind: TabActivity.Kind,
        for key: Key,
        id: UUID,
        message: String,
        chatID: String?,
        isUnseen: Bool,
        at date: Date = Date()
    ) {
        let failure = TabActivity.Failure(id: id, message: message, at: date, chatID: chatID, isUnseen: isUnseen)
        update { entries in
            switch kind {
            case .builder: entries[key, default: TabActivity()].builderFailure = failure
            case .oracle: entries[key, default: TabActivity()].oracleFailure = failure
            }
        }
    }

    func recordBuilderAnswer(_ route: ContextBuilderGeneratedAnswerRoute) {
        update { entries in
            entries[Key(workspaceID: route.workspaceID, tabID: route.tabID), default: TabActivity()].builderAnswer = route
        }
    }

    func markFailuresSeen(for key: Key) {
        update { entries in
            entries[key]?.builderFailure?.isUnseen = false
            entries[key]?.oracleFailure?.isUnseen = false
        }
    }

    func removeEntry(for key: Key) {
        update { $0[key] = nil }
    }

    private func tabs(in workspaceID: UUID?, where include: (TabActivity) -> Bool) -> Set<UUID> {
        guard let workspaceID else { return [] }
        return Set(entries.filter { $0.key.workspaceID == workspaceID && include($0.value) }.map(\.key.tabID))
    }

    /// Publishes only a real change.
    private func update(_ change: (inout [Key: TabActivity]) -> Void) {
        var next = entries
        change(&next)
        if next != entries {
            entries = next
        }
    }
}
