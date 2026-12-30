import Combine
import RepoPromptDomainRuntime
import SwiftUI

// MARK: - Oracle Pill

enum AgentOraclePillLogic {
    struct ExplicitOpenRequest: Equatable {
        let generation: UInt64
        let workspaceID: UUID
        let tabID: UUID
        let chatID: String
        let presentation: AgentOraclePopoverPresentation
    }

    static func explicitOpenRequest(
        chatID rawChatID: String,
        workspaceID: UUID,
        tabID: UUID,
        generation: UInt64,
        presentation: AgentOraclePopoverPresentation = .standard
    ) -> ExplicitOpenRequest? {
        let chatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatID.isEmpty else { return nil }
        return ExplicitOpenRequest(
            generation: generation,
            workspaceID: workspaceID,
            tabID: tabID,
            chatID: chatID,
            presentation: presentation
        )
    }

    static func transcriptActionPolicy(
        for presentation: AgentOraclePopoverPresentation
    ) -> ChatTranscriptActionPolicy {
        switch presentation {
        case .standard:
            .standard
        case .generatedAnswerReadOnly:
            .nonMutating
        }
    }

    static func shouldPresent(
        session: ChatSession,
        for request: ExplicitOpenRequest,
        currentGeneration: UInt64,
        currentWorkspaceID: UUID?,
        currentTabID: UUID?,
        agentID: UUID? = nil,
        runID: UUID? = nil
    ) -> Bool {
        guard request.generation == currentGeneration,
              request.workspaceID == currentWorkspaceID,
              request.tabID == currentTabID,
              session.workspaceID == request.workspaceID,
              session.composeTabID == request.tabID,
              session.oracleGroup == nil || isGroupAnchor(session, agentID: agentID, runID: runID) else { return false }
        return Self.session(matchingChatID: request.chatID, in: [session]) != nil
    }

    static func hasRenderableMessages(session: ChatSession, liveMessageCount: Int?) -> Bool {
        if let liveMessageCount {
            return liveMessageCount > 0
        }
        return session.hasMessages
    }

    static func isGroupAnchor(_ session: ChatSession, agentID: UUID?, runID: UUID?) -> Bool {
        guard session.validOracleGroup != nil else { return false }
        if isUnowned(session) {
            return true
        }
        return session.agentModeSessionID == agentID && (agentID != nil || session.agentModeRunID == runID)
    }

    private static func isUnowned(_ session: ChatSession) -> Bool {
        session.agentModeSessionID == nil && session.agentModeRunID == nil
    }

    static func eligibleSessions(
        sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>,
        liveMessageCount: (UUID) -> Int?,
        activeAgentSessionID: UUID? = nil,
        activeRunID: UUID? = nil
    ) -> [ChatSession] {
        let renderable = sessions.filter { session in
            if session.oracleGroup != nil, !isGroupAnchor(session, agentID: activeAgentSessionID, runID: activeRunID) {
                return false
            }
            return hasRenderableMessages(session: session, liveMessageCount: liveMessageCount(session.id))
                || streamingSessionIDs.contains(session.id)
        }
        guard activeAgentSessionID != nil || activeRunID != nil else { return renderable }

        func matchesAgent(_ session: ChatSession) -> Bool {
            guard let activeAgentSessionID else { return true }
            return session.agentModeSessionID == activeAgentSessionID
        }
        let exactRunMatches = activeRunID == nil ? [] : renderable.filter {
            matchesAgent($0) && $0.agentModeRunID == activeRunID
        }
        let own: [ChatSession] = if !exactRunMatches.isEmpty {
            exactRunMatches
        } else if let activeAgentSessionID {
            // A new process run must not hide completed Oracle results from the same agent session.
            renderable.filter { $0.agentModeSessionID == activeAgentSessionID }
        } else {
            // A pill that knows only its run shows the chats that have an agent session but no run.
            renderable.filter { $0.agentModeSessionID != nil && $0.agentModeRunID == nil }
        }

        // A chat of an MCP client or of the user has no owner. If the agent has no chat, all of them show. Otherwise only
        // those that are answering show, after the agent's own. A group shows with all of its chats, because its primary
        // stands for it in the menu and can finish first.
        let unowned = renderable.filter(isUnowned)
        guard !own.isEmpty else { return unowned }
        let answering = unowned.filter { streamingSessionIDs.contains($0.id) }
        return own + unowned.filter { chat in
            answering.contains { $0.id == chat.id || $0.sharesOracleGroup(with: chat) }
        }
    }

    static func latestSession(
        in sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> ChatSession? {
        latestStreamingSession(in: sessions, streamingSessionIDs: streamingSessionIDs)
            ?? primaryChat(for: sessions.max(by: { $0.savedAt < $1.savedAt }), in: sessions)
    }

    static func latestStreamingSession(
        in sessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> ChatSession? {
        let latest = sessions.filter { streamingSessionIDs.contains($0.id) }.max { $0.savedAt < $1.savedAt }
        return primaryChat(for: latest, in: sessions)
    }

    /// The chat that the agent's running card opens while it doesn't know its chat yet. A chat without an owner counts only
    /// if no chat of the agent is eligible, running or finished.
    static func runningCardSession(in eligible: [ChatSession], streamingSessionIDs: Set<UUID>) -> ChatSession? {
        let own = eligible.filter { !isUnowned($0) }
        return latestStreamingSession(in: own.isEmpty ? eligible : own, streamingSessionIDs: streamingSessionIDs)
    }

    /// The chat that stands for `chat`'s group: its primary, or the first other one if the primary has no messages left.
    static func primaryChat(for chat: ChatSession?, in sessions: [ChatSession]) -> ChatSession? {
        guard let group = chat?.oracleGroup else { return chat }
        return group.members.lazy.compactMap { member in
            sessions.first { $0.id == member.chatID && $0.oracleGroup == group }
        }.first ?? chat
    }

    static func reconciledPresentedSessionID(
        currentSessionID: UUID?,
        isExplicit: Bool,
        currentWorkspaceID: UUID?,
        sameTabSessions: [ChatSession],
        eligibleSessions: [ChatSession],
        streamingSessionIDs: Set<UUID>
    ) -> UUID? {
        let sameWorkspaceSessions = sameTabSessions.filter { $0.workspaceID == currentWorkspaceID }
        let sameWorkspaceEligibleSessions = eligibleSessions.filter { $0.workspaceID == currentWorkspaceID }
        let shown = sameWorkspaceSessions.first { $0.id == currentSessionID }
        if isExplicit {
            return shown?.id
        }

        // A chat without an owner is eligible beside the agent's own chats only while it's answering, but the user can
        // still be reading it when the agent's run changes.
        if let shown, isUnowned(shown) || sameWorkspaceEligibleSessions.contains(where: { $0.id == shown.id }) {
            return shown.id
        }
        return latestSession(in: sameWorkspaceEligibleSessions, streamingSessionIDs: streamingSessionIDs)?.id
    }

    static func session(matchingChatID raw: String, in sessions: [ChatSession]) -> ChatSession? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let targetUUID = UUID(uuidString: trimmed)
        let matches = sessions.filter { session in
            if let targetUUID {
                return session.id == targetUUID
            }
            return session.shortID == trimmed
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }
}

/// Pill that appears when there are oracle chat sessions for the current tab.
/// More prominent when streaming. Clicking opens a wide popover with chat transcript.
struct AgentOraclePill: View {
    @ObservedObject var oracleViewModel: OracleViewModel
    let windowID: Int
    let currentTabID: UUID?
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?

    struct PopoverPresentation {
        let anchor: ChatSession
        let isExplicit: Bool
        let route: AgentOraclePopoverPresentation
        var loadError: String?

        var followsTab: Bool {
            !isExplicit && anchor.oracleGroup == nil
        }

        func accepts(_ chat: ChatSession) -> Bool {
            guard anchor.oracleGroup == nil else { return chat.sharesOracleGroup(with: anchor) }
            return chat.oracleGroup == nil && chat.id == anchor.id && chat.workspaceID == anchor.workspaceID
                && chat.composeTabID == anchor.composeTabID
        }

        func actionPolicy(currentSessionID: UUID?) -> ChatTranscriptActionPolicy {
            if anchor.oracleGroup != nil, anchor.id != currentSessionID {
                return .nonMutating
            }
            return AgentOraclePillLogic.transcriptActionPolicy(for: route)
        }
    }

    @State private var presentedPopover: PopoverPresentation?
    @State private var autoScrollEnabled = false
    /// Showing another chat would discard an edit that is open in the shown one.
    @State private var hasOpenEdit = false
    @State private var openRequestGeneration: UInt64 = 0
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    var workspaceChanges: some Publisher<UUID?, Never> {
        oracleViewModel.workspaceManager.$activeWorkspaceID.removeDuplicates().dropFirst()
    }

    private var eligibleTabSessions: [ChatSession] {
        eligibleTabSessions(runID: activeRunID)
    }

    private func eligibleTabSessions(runID: UUID?) -> [ChatSession] {
        guard let tabID = currentTabID else { return [] }
        return AgentOraclePillLogic.eligibleSessions(
            sessions: oracleViewModel.sessions(forTabID: tabID).filter {
                $0.oracleGroup == nil || $0.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
            },
            streamingSessionIDs: oracleViewModel.streamingSessions,
            liveMessageCount: { oracleViewModel.liveMessageCount(for: $0) },
            activeAgentSessionID: activeAgentSessionID,
            activeRunID: runID
        )
    }

    /// The chat that the popover shows and those it can switch to, newest first. They are the pill's chats, for an
    /// agent from all of its runs, because a fork has no run. A group is one entry.
    func menuSessions(showing shown: ChatSession) -> [ChatSession] {
        var chats = eligibleTabSessions(runID: activeAgentSessionID == nil ? activeRunID : nil)
        if !chats.contains(where: { $0.id == shown.id }) {
            chats.append(shown)
        }
        return chats.filter { AgentOraclePillLogic.primaryChat(for: $0, in: chats)?.id == $0.id }.sorted { $0.savedAt > $1.savedAt }
    }

    private var latestTabSession: ChatSession? {
        AgentOraclePillLogic.latestSession(
            in: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        )
    }

    private var isStreaming: Bool {
        eligibleTabSessions.contains { oracleViewModel.streamingSessions.contains($0.id) }
    }

    func presentedSession(for presentation: PopoverPresentation) -> ChatSession? {
        guard let tabID = currentTabID, let session = oracleViewModel.sessions.first(where: { $0.id == presentation.anchor.id }),
              session.composeTabID == tabID, presentation.accepts(session),
              presentation.followsTab || session.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID,
              session.oracleGroup == nil || AgentOraclePillLogic.isGroupAnchor(session, agentID: activeAgentSessionID, runID: activeRunID)
        else { return nil }
        return session
    }

    func stopAction(for presentation: PopoverPresentation) -> (@MainActor () async -> Void)? {
        guard presentation.route == .standard,
              let session = presentedSession(for: presentation),
              // The run or client that asked can be gone while the answer is still coming in.
              session.agentModeSessionID == nil || session.agentModeSessionID == activeAgentSessionID,
              oracleViewModel.isSessionStreaming(session.id),
              let queryID = oracleViewModel.activeQueryId(for: session.id) else { return nil }

        return { [sessionID = session.id] in
            guard presentedSession(for: presentation) != nil else { return }
            await oracleViewModel.cancelStreaming(in: sessionID, ifActiveQueryIs: queryID)
        }
    }

    private func popoverSubtitle(_ session: ChatSession) -> String {
        if session.id == latestTabSession?.id {
            return "Latest tab chat"
        }
        return session.name
    }

    /// A menu of the tab's chats. A tab's only chat and a read-only answer get a title instead.
    @ViewBuilder
    private func chatMenu(_ presentation: PopoverPresentation, session: ChatSession) -> some View {
        let chats = menuSessions(showing: session)
        let shown = AgentOraclePillLogic.primaryChat(for: session, in: chats)?.id
        if presentation.route == .standard, chats.count > 1 {
            Picker("Oracle chat", selection: Binding(get: { shown }, set: { id in
                if let chat = chats.first(where: { $0.id == id }) {
                    openPopover(chatID: chat.id.uuidString, workspaceID: chat.workspaceID)
                }
            })) {
                ForEach(chats) { chat in
                    Text("\(chat.name) · \(chat.savedAt.formatted(.dateTime.month().day().hour().minute()))").tag(Optional(chat.id))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .disabled(hasOpenEdit)
            .frame(maxWidth: fontPreset.scaledClamped(360, max: 480), alignment: .trailing)
        } else {
            Text(popoverSubtitle(session))
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var pillLabel: String {
        guard let group = latestTabSession?.oracleGroup else { return "Oracle" }
        return "Oracles · \(group.members.count)"
    }

    var body: some View {
        #if DEBUG
            let _ = AgentModePerfDiagnostics.increment("ui.body.statusPills.oracle")
        #endif
        let presentation = presentedPopover
        let selected = presentation.flatMap { presentedSession(for: $0) }
        ZStack {
            if latestTabSession != nil {
                let cornerRadius = AgentPillMetrics.cornerRadius()
                Button {
                    if let latestTabSession {
                        openSession(latestTabSession)
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isStreaming {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "brain")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                                .foregroundStyle(.secondary)
                        }
                        Text(pillLabel)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: isStreaming ? .semibold : .medium))
                            .foregroundStyle(isStreaming ? .primary : .secondary)
                    }
                    .padding(.horizontal, AgentPillMetrics.horizontalPadding())
                    .frame(height: AgentPillMetrics.height())
                    .background(isStreaming ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.ultraThinMaterial))
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(isStreaming ? Color.purple.opacity(0.4) : Color.secondary.opacity(0.15), lineWidth: isStreaming ? 1 : 0.5)
                    )
                    .shadow(color: isStreaming ? Color.purple.opacity(0.15) : .clear, radius: 4, y: 1)
                }
                .buttonStyle(.plain)
                .hoverTooltip(isStreaming ? "Oracle is thinking — click to view the live chat" : "Open the latest Oracle chat for this tab", .top)
                .animation(.easeInOut(duration: 0.2), value: isStreaming)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAgentOraclePopover)) { note in
            if let route = AgentOraclePopoverRoute(notificationUserInfo: note.userInfo) {
                guard route.windowID == windowID,
                      route.tabID == currentTabID,
                      route.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
                else { return }
                openPopover(
                    chatID: route.chatID,
                    workspaceID: route.workspaceID,
                    presentation: route.presentation
                )
                return
            }
            guard let route = AgentOracleLatestPopoverRoute(notificationUserInfo: note.userInfo),
                  route.windowID == windowID,
                  route.tabID == currentTabID,
                  route.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
            else { return }
            openRunningCardSession()
        }
        .popover(isPresented: Binding(
            get: { presentedPopover != nil },
            set: {
                if !$0 {
                    dismissPopover()
                }
            }
        ), arrowEdge: .bottom) {
            if let presentation, let selected {
                oraclePopoverContent(presentation, session: selected)
            }
        }
        .onChange(of: presentedPopover != nil && selected == nil) { _, invalid in
            guard invalid, let presentation else { return }
            if !presentation.followsTab || presentation.anchor.composeTabID == currentTabID {
                dismissPopover()
            }
        }
        .onDisappear { dismissPopover() }
        .onChange(of: [currentTabID, activeAgentSessionID, activeRunID]) { _, _ in
            openRequestGeneration &+= 1
            reconcilePresentedSession()
        }
        .onReceive(workspaceChanges) { _ in dismissPopover() }
    }

    @ViewBuilder
    private func oraclePopoverContent(_ presentation: PopoverPresentation, session: ChatSession) -> some View {
        // Keep the popover size independent of line wrapping in the streaming answer.
        let popoverWidth = fontPreset.scaledClamped(800, max: 1040)
        let popoverHeight = fontPreset.scaledClamped(580, max: 760)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Oracle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                if oracleViewModel.isSessionStreaming(session.id) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                }
                if let stop = stopAction(for: presentation) {
                    Button("Stop") {
                        Task { await stop() }
                    }
                    .controlSize(.small)
                }
                Spacer()
                chatMenu(presentation, session: session)
            }

            if session.oracleGroup != nil {
                laneButtons(for: session.id)
                    .disabled(hasOpenEdit)
            }

            let transcript = ChatMessagesView(
                viewModel: oracleViewModel,
                autoScrollEnabled: $autoScrollEnabled,
                bottomOcclusion: 0,
                showsScrollControls: true,
                autoScrollOnAppear: true,
                sessionIDOverride: session.id,
                actionPolicy: presentation.actionPolicy(currentSessionID: oracleViewModel.currentSessionID)
            )
            .id(session.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            if let error = presentation.loadError {
                ErrorMessagesBubbleView(errors: [error])
            }
            if presentation.loadError == nil || !session.isListStub {
                transcript
            }
        }
        .padding(14)
        .frame(width: popoverWidth, height: popoverHeight)
        .onPreferenceChange(OpenEditKey.self) { hasOpenEdit = $0 }
    }

    func laneButtons(for sessionID: UUID) -> LaneButtons {
        LaneButtons(oracle: oracleViewModel, anchorID: sessionID, tabID: currentTabID, agentID: activeAgentSessionID, runID: activeRunID) { id in
            guard let choice = presentedPopover, choice.anchor.id == sessionID, presentedSession(for: choice) != nil else { return }
            openPopover(chatID: id.uuidString, workspaceID: choice.anchor.workspaceID, expected: choice)
        }
    }

    struct LaneButtons: View {
        @ObservedObject var oracle: OracleViewModel
        let anchorID: UUID
        let tabID: UUID?
        let agentID: UUID?
        let runID: UUID?
        let select: (UUID) -> Void

        struct Lane: Identifiable {
            let id: UUID
            let name: String
            let model: String
            let status: String
            let answeringSince: Date?
        }

        var lanes: [Lane] {
            guard let tabID, let anchor = oracle.sessions.first(where: { $0.id == anchorID }),
                  OracleViewModel.sessionBelongsToResolvedTab(anchor, tabID: tabID),
                  AgentOraclePillLogic.isGroupAnchor(anchor, agentID: agentID, runID: runID),
                  let group = anchor.oracleGroup,
                  let workspaceID = oracle.workspaceManager.activeWorkspaceID, anchor.workspaceID == workspaceID else { return [] }
            // Another window can save a newer run for some of a group's chats, so siblings only have to match the session.
            return group.members.enumerated().compactMap { index, member in
                guard let chat = oracle.sessions.first(where: { $0.id == member.chatID }),
                      chat.sharesOracleGroup(with: anchor) else { return nil }
                let outcome = oracle.latestOracleLaneOutcome(for: chat)
                let model = outcome?.answerMessageID.flatMap { oracle.oracleAnswerModel($0, in: chat) }
                let answering = oracle.answeringOracleLanes[group.groupID]
                let isAnswering = answering?.contains(chat.id) == true
                let status: String = if answering != nil {
                    isAnswering ? "answering" : "Settled · awaiting group"
                } else if let outcome {
                    outcome.status == .failed ? "failed" + (outcome.message.map { ": \($0)" } ?? "") : outcome.status.rawValue
                } else {
                    "No result saved"
                }
                let label = model ?? AIModel.fromModelName(member.modelRaw)?.displayName ?? member.modelRaw
                return Lane(
                    id: chat.id, name: OracleRosterContract.displayLabel(laneIndex: index), model: label, status: status,
                    // The empty answer is added when the request begins.
                    answeringSince: isAnswering ? oracle.activeQueryId(for: chat.id).flatMap { oracle.getChatMessage(withId: $0)?.timestamp } : nil
                )
            }
        }

        var body: some View {
            VStack(spacing: 3) {
                ForEach(lanes) { lane in
                    let description = "\(lane.name) · \(lane.model) · \(lane.status)"
                    Button {
                        select(lane.id)
                    } label: {
                        HStack {
                            Text(lane.name).fixedSize()
                            Text(lane.model).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            Group {
                                if let since = lane.answeringSince {
                                    AnsweringTimeText(label: lane.status, since: since)
                                } else {
                                    Text(lane.status)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .tint(lane.id == anchorID ? Color.accentColor : Color.secondary)
                    .hoverTooltip(description, .top)
                    .accessibilityLabel(description)
                    .accessibilityAddTraits(lane.id == anchorID ? .isSelected : [])
                }
            }
        }
    }

    private func reconcilePresentedSession() {
        guard let presentation = presentedPopover, presentation.followsTab else { return }
        let sameTabSessions = currentTabID.map { oracleViewModel.sessions(forTabID: $0) } ?? []
        let resolvedID = AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: presentation.anchor.id,
            isExplicit: presentation.isExplicit,
            currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
            sameTabSessions: sameTabSessions,
            eligibleSessions: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        )
        guard resolvedID != presentation.anchor.id else { return }
        dismissPopover()
        if let target = sameTabSessions.first(where: { $0.id == resolvedID }) {
            openSession(target)
        }
    }

    private func dismissPopover() {
        openRequestGeneration &+= 1
        present(nil)
    }

    private func present(_ choice: PopoverPresentation?) {
        // The old transcript releases its pin before the new view's task can acquire one.
        if let choice {
            oracleViewModel.pinSession(choice.anchor.id)
        } else {
            hasOpenEdit = false
        }
        let previous = presentedPopover
        presentedPopover = choice
        if let previous {
            oracleViewModel.unpinSession(previous.anchor.id)
        }
    }

    private func openRunningCardSession() {
        guard let target = AgentOraclePillLogic.runningCardSession(
            in: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        ) else { return }
        openSession(target)
    }

    private func openSession(_ target: ChatSession) {
        let choice = PopoverPresentation(anchor: target.listStub(), isExplicit: false, route: .standard)
        if target.oracleGroup == nil {
            openRequestGeneration &+= 1
            present(choice)
            return
        }
        openPopover(chatID: target.id.uuidString, workspaceID: target.workspaceID, expected: choice)
    }

    private func openPopover(
        chatID: String,
        workspaceID: UUID?,
        presentation: AgentOraclePopoverPresentation = .standard,
        expected: PopoverPresentation? = nil
    ) {
        guard let tabID = currentTabID else { return }
        openRequestGeneration &+= 1
        let generation = openRequestGeneration

        let candidates = oracleViewModel.sessions(forTabID: tabID).filter { $0.workspaceID == workspaceID }
        let known = AgentOraclePillLogic.session(matchingChatID: chatID, in: candidates)
        let scope = expected ?? known.map { PopoverPresentation(anchor: $0.listStub(), isExplicit: true, route: presentation) }
        if let known, scope?.accepts(known) != true {
            return
        }
        guard let workspaceID,
              let request = AgentOraclePillLogic.explicitOpenRequest(
                  chatID: chatID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  generation: generation,
                  presentation: presentation
              ) else { return }

        Task { @MainActor in
            guard generation == openRequestGeneration else { return }
            if let known {
                oracleViewModel.pinSession(known.id)
            }
            defer {
                if let known {
                    oracleViewModel.unpinSession(known.id, unload: presentedPopover?.anchor.id != known.id)
                }
            }
            guard let choice = await loadPresentation(for: request, expected: scope, currentGeneration: openRequestGeneration) else { return }
            present(choice)
        }
    }

    func loadPresentation(
        for request: AgentOraclePillLogic.ExplicitOpenRequest, expected: PopoverPresentation?,
        currentGeneration: @autoclosure () -> UInt64
    ) async -> PopoverPresentation? {
        let history = oracleViewModel.workspaceChatSessionLoadGeneration
        func resolve(_ id: String) async -> ChatSession? {
            await oracleViewModel.resolveExactSessionForPopover(chatID: id, workspaceID: request.workspaceID, tabID: request.tabID)
        }
        if let target = await resolve(request.chatID) {
            return resolvedPresentation(target, for: request, expected: expected, currentGeneration: currentGeneration())
        }

        guard var choice = expected, let anchor = presentedSession(for: choice) else { return nil }
        let candidates = oracleViewModel.sessions.filter { choice.accepts($0) }
        guard let failed = AgentOraclePillLogic.session(matchingChatID: request.chatID, in: candidates) else { return nil }
        let lanes = laneButtons(for: anchor.id).lanes
        let failedLane = lanes.first { $0.id == failed.id }
        guard failedLane != nil || anchor.oracleGroup == nil else { return nil }
        if !choice.isExplicit, failed.id == anchor.id {
            for lane in lanes where lane.id != failed.id {
                guard request.generation == currentGeneration(), !Task.isCancelled else { return nil }
                guard let sibling = await resolve(lane.id.uuidString), choice.accepts(sibling) else { continue }
                choice = PopoverPresentation(anchor: sibling.listStub(), isExplicit: false, route: choice.route)
                break
            }
        }
        guard request.generation == currentGeneration(), !Task.isCancelled, history == oracleViewModel.workspaceChatSessionLoadGeneration else { return nil }
        choice.loadError = failedLane.map { "Couldn't load the chat with \($0.model) (\($0.name))." } ?? "Couldn't load this chat."
        return choice
    }

    func resolvedPresentation(
        _ target: ChatSession,
        for request: AgentOraclePillLogic.ExplicitOpenRequest,
        expected: PopoverPresentation?,
        currentGeneration: UInt64
    ) -> PopoverPresentation? {
        guard AgentOraclePillLogic.shouldPresent(
            session: target, for: request, currentGeneration: currentGeneration,
            currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
            currentTabID: currentTabID, agentID: activeAgentSessionID, runID: activeRunID
        ), expected?.accepts(target) ?? true else { return nil }
        return PopoverPresentation(
            anchor: target.listStub(), isExplicit: expected?.isExplicit ?? true, route: expected?.route ?? request.presentation
        )
    }
}
