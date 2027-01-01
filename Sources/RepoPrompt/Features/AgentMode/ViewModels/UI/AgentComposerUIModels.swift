import Foundation

enum AgentComposerDraftRestorationReducer {
    static func compose(restoredText: String, above existingText: String) -> String {
        let restoredIsEmpty = restoredText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !restoredIsEmpty else { return existingText }
        let existingIsEmpty = existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !existingIsEmpty else { return restoredText }
        return restoredText + "\n" + existingText
    }

    /// Whether the draft still holds a text that was sent from it, ignoring whitespace around both: the two
    /// are equal, or the draft starts or ends with the text and whitespace comes next to it. The draft can
    /// have been continued or replaced since the send. A short text can also be part of an unrelated new
    /// draft, so anything else counts as not held. The caller then puts the text back, and a second copy is
    /// better than a lost message.
    static func draft(_ rawDraft: String, stillHolds rawSentText: String) -> Bool {
        let sentText = rawSentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return draft == sentText
            || (draft.hasPrefix(sentText) && draft.dropFirst(sentText.count).first?.isWhitespace == true)
            || (draft.hasSuffix(sentText) && draft.dropLast(sentText.count).last?.isWhitespace == true)
    }
}

/// A message the composer shows for a moment, in the chat it is about, without changing the draft.
struct AgentComposerNotice: Equatable {
    let tabID: UUID
    let message: String
}

struct AgentDraftRestorationProps: Equatable {
    let id: UUID
    let tabID: UUID
    let message: String

    init(_ event: AgentModeViewModel.DraftRestorationEvent) {
        id = event.id
        tabID = event.tabID
        message = event.message
    }
}

struct AgentStagedSlashCommandProps: Equatable {
    enum Kind: Equatable {
        case codexGoal
    }

    enum GoalAction: String, Equatable {
        case setObjective
        case show
        case pause
        case resume
        case clear
    }

    let kind: Kind
    let displayText: String
    let action: GoalAction
    let selectedWorkflowName: String?
    let appliesSelectedWorkflowContext: Bool
}

struct AgentRunCancelTarget: Equatable {
    let tabID: UUID
    let expectedRunID: UUID?
    let expectedActiveAgentSessionID: UUID?
    let expectedRunAttemptID: UUID?
    let expectedPendingUserInputRequestID: CodexAppServerRequestID?
}

struct AgentComposerSubmitTarget: Equatable {
    enum Route: String, Equatable {
        case existingAgentSession
        case createAgentSessionFromSourceTab
    }

    let tabID: UUID
    let route: Route
    let expectedSourceTabSessionIdentity: ObjectIdentifier
    let expectedSourceAgentSessionID: UUID?
    let expectedPersistentBindingIdentity: AgentPersistentSessionBindingIdentity?
    let expectedBindingTransitionGeneration: UInt64
    // Exact freshness guards for unlinked first-send targets. For an existing
    // persistent session, these remain render-time diagnostics while live routing
    // selects the current run and attempt at send time.
    let expectedRunState: AgentSessionRunState
    let expectedRunID: UUID?
    let expectedRunAttemptID: UUID?
    /// One-shot render identity claimed before submission performs any async work.
    let expectedSubmissionToken: UUID
    let expectedInitialStartLocation: AgentModeViewModel.InitialStartLocation?
}

struct AgentComposerSubmitAttempt: Equatable {
    let id: UUID
    let target: AgentComposerSubmitTarget
    let inputRevision: UInt64
    let noticeRevision: UInt64
    let rawDraftSnapshot: String

    var sourceTabID: UUID {
        target.tabID
    }

    var sourceTabSessionIdentity: ObjectIdentifier {
        target.expectedSourceTabSessionIdentity
    }

    var capturedSubmissionToken: UUID {
        target.expectedSubmissionToken
    }
}

struct AgentComposerSubmissionLatch {
    struct CompletionEffects: Equatable {
        let matchedAttempt: Bool
        let shouldClearInput: Bool
        let blockedMessage: String?

        static let stale = CompletionEffects(
            matchedAttempt: false,
            shouldClearInput: false,
            blockedMessage: nil
        )
    }

    private(set) var activeAttemptsByTabID: [UUID: AgentComposerSubmitAttempt] = [:]
    private(set) var inputRevision: UInt64 = 0
    private(set) var noticeRevision: UInt64 = 0

    func isLatched(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeAttemptsByTabID[tabID] != nil
    }

    func activeAttemptID(for tabID: UUID?) -> UUID? {
        guard let tabID else { return nil }
        return activeAttemptsByTabID[tabID]?.id
    }

    mutating func advanceInputRevision() {
        inputRevision &+= 1
    }

    mutating func advanceNoticeRevision() {
        noticeRevision &+= 1
    }

    mutating func begin(
        target: AgentComposerSubmitTarget,
        rawDraftSnapshot: String,
        attemptID: UUID = UUID()
    ) -> AgentComposerSubmitAttempt? {
        guard activeAttemptsByTabID[target.tabID] == nil else { return nil }
        let attempt = AgentComposerSubmitAttempt(
            id: attemptID,
            target: target,
            inputRevision: inputRevision,
            noticeRevision: noticeRevision,
            rawDraftSnapshot: rawDraftSnapshot
        )
        activeAttemptsByTabID[target.tabID] = attempt
        return attempt
    }

    @discardableResult
    mutating func cancel(_ attempt: AgentComposerSubmitAttempt) -> Bool {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else { return false }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)
        return true
    }

    mutating func complete(
        _ attempt: AgentComposerSubmitAttempt,
        result: AgentModeViewModel.UserTurnSubmissionResult,
        currentTabID: UUID?,
        currentRawDraft: String
    ) -> CompletionEffects {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else {
            return .stale
        }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)

        let inputStillMatches = currentTabID == attempt.sourceTabID
            && inputRevision == attempt.inputRevision
            && currentRawDraft == attempt.rawDraftSnapshot
        switch result {
        case .submitted, .submittedControlPlaneCommand:
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: inputStillMatches,
                blockedMessage: nil
            )
        case let .blocked(message):
            let mayPublishNotice = inputStillMatches && noticeRevision == attempt.noticeRevision
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: false,
                blockedMessage: mayPublishNotice ? message : nil
            )
        }
    }
}

enum AgentComposerModelParameterChipEmphasis: Equatable {
    case standard
    case accent
    case warning
}

struct AgentComposerModelParameterControlProps: Equatable, Identifiable {
    let providerID: ACPProviderID
    let kind: ACPModelParameterKind
    let baseModelRaw: String
    let configID: String
    let displayName: String
    let selectedValueRaw: String
    let selectedDisplayName: String
    let choices: [ACPModelParameterChoice]
    /// OpenCode only: the demand-scoped discovery key this control's metadata came from. The
    /// setter rejects a click whose key is missing or no longer matches the current target, so a
    /// stale menu can never retarget a selection to a different workspace/model. Cursor leaves
    /// this nil (its catalogue is static and needs no demand-scoped authority).
    let openCodeDiscoveryKey: OpenCodeACPModelParameterKey?
    /// Distribution recovery: true when this control was projected from a live definition
    /// (discovery metadata exists for the target). False when it was synthesized from saved
    /// intent alone — nothing is advertised, so the only honest actions are clearing the pin or
    /// waiting for discovery to succeed. Cursor controls are always live (static catalogue).
    let hasLiveDefinition: Bool

    var id: String {
        "\(kind.rawValue):\(configID)"
    }

    var accessibilityLabel: String {
        displayName
    }

    var isSavedValueUnavailable: Bool {
        providerID == .openCode && !choices.contains { $0.rawValue == selectedValueRaw }
    }

    var chipEmphasis: AgentComposerModelParameterChipEmphasis {
        if isSavedValueUnavailable {
            return .warning
        }
        if kind == .speed, selectedDisplayName.caseInsensitiveCompare("fast") == .orderedSame {
            return .accent
        }
        return .standard
    }

    var showsUnavailableWarningIndicator: Bool {
        chipEmphasis == .warning
    }

    /// Hover guidance only when it carries information the control itself doesn't already
    /// show. A normal control repeats nothing (its label already names the parameter), so it
    /// gets no tooltip; a saved-but-unadvertised value explains itself because the orange warning
    /// indicator alone doesn't say what to do about it.
    var tooltip: String? {
        guard isSavedValueUnavailable else { return nil }
        return hasLiveDefinition
            ? "Saved \(displayName) value ‘\(selectedValueRaw)’ is not currently advertised. Choose a supported value before running."
            : "Saved \(displayName) value ‘\(selectedValueRaw)’ is not currently advertised. Clear it to run with the model's default."
    }

    var accessibilityValue: String {
        isSavedValueUnavailable ? "\(selectedDisplayName), unavailable" : selectedDisplayName
    }
}

struct AgentComposerProps: Equatable {
    let currentTabID: UUID?
    /// The saved chat in the tab, or nil before it has one.
    let agentSessionID: UUID?
    let submitTarget: AgentComposerSubmitTarget?
    /// Why the message can't be sent yet, while the chat loads.
    let chatLoadingMessage: String?
    let attachments: AgentAttachmentStripSnapshot
    let runState: AgentSessionRunState
    let cancelTarget: AgentRunCancelTarget?
    let isAgentBusy: Bool
    let isWaitingForInstruction: Bool
    let canUseLinkedAgentSession: Bool
    let isCurrentTabMCPControlled: Bool
    let areModelControlsDisabled: Bool
    let providerControls: AgentProviderControlsBinding?
    let isCodexRunActive: Bool
    let hasAvailableAgentProviders: Bool
    let canSendWithCurrentProvider: Bool
    let unavailableSelectedAgentMessage: String?
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedModelDisplayName: String
    let selectedReasoningEffortRaw: String?
    let selectedReasoningEffortDisplayName: String
    /// Efforts the selected Claude model offers. Held here so a new reported model list that
    /// changes only the efforts still publishes; empty hides the effort control.
    let claudeEfforts: [ClaudeCodeEffortLevel]
    let acpModelParameterControls: [AgentComposerModelParameterControlProps]
    let availableAgents: [AgentProviderKind]
    let isProviderPickerLockedForCurrentTab: Bool
    let isAgentPickerDisabledForPendingStartup: Bool
    let lockedAgentSelectionMessage: String?
    let autoEditEnabled: Bool
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let draftRestorationEvent: AgentDraftRestorationProps?
    let fileTagLookupContextIdentity: AgentWorkspaceLookupContextIdentity

    /// An encoded effort takes precedence over the saved preference. Claude chooses the default if it dropped that effort.
    var selectedClaudeEffort: ClaudeCodeEffortLevel? {
        let stored = providerControls?.claudeTools?.effortLevel
        guard selectedAgent == .claudeCode else { return stored }
        let requested = ClaudeModelSpecifier(raw: selectedModelRaw).explicitEffortLevel ?? stored
        return requested.flatMap { claudeEfforts.contains($0) ? $0 : nil }
    }

    static let empty = AgentComposerProps(
        currentTabID: nil,
        agentSessionID: nil,
        submitTarget: nil,
        chatLoadingMessage: nil,
        attachments: AgentAttachmentStripSnapshot(
            imageAttachments: [],
            taggedFileAttachments: []
        ),
        runState: .idle,
        cancelTarget: nil,
        isAgentBusy: false,
        isWaitingForInstruction: false,
        canUseLinkedAgentSession: false,
        isCurrentTabMCPControlled: false,
        areModelControlsDisabled: false,
        providerControls: nil,
        isCodexRunActive: false,
        hasAvailableAgentProviders: false,
        canSendWithCurrentProvider: false,
        unavailableSelectedAgentMessage: nil,
        selectedAgent: .claudeCode,
        selectedModelRaw: AgentModel.defaultModel.rawValue,
        selectedModelDisplayName: AgentModel.defaultModel.displayName,
        selectedReasoningEffortRaw: nil,
        selectedReasoningEffortDisplayName: "",
        claudeEfforts: [],
        acpModelParameterControls: [],
        availableAgents: [],
        isProviderPickerLockedForCurrentTab: false,
        isAgentPickerDisabledForPendingStartup: false,
        lockedAgentSelectionMessage: nil,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        stagedSlashCommand: nil,
        draftRestorationEvent: nil,
        fileTagLookupContextIdentity: AgentWorkspaceLookupContextSource(
            activeAgentSessionID: nil,
            worktreeBindings: []
        ).identity
    )
}
