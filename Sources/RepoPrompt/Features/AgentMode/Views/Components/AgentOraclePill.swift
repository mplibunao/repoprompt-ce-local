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
        currentTabID: UUID?
    ) -> Bool {
        guard request.generation == currentGeneration,
              request.workspaceID == currentWorkspaceID,
              request.tabID == currentTabID,
              session.workspaceID == request.workspaceID,
              session.composeTabID == request.tabID else { return false }
        return Self.session(matchingChatID: request.chatID, in: [session]) != nil
    }

    static func hasRenderableMessages(session: ChatSession, liveMessageCount: Int?) -> Bool {
        if let liveMessageCount {
            return liveMessageCount > 0
        }
        return session.hasMessages
    }

    static func isGroupAnchor(_ session: ChatSession, agentID: UUID?, runID: UUID?) -> Bool {
        guard let group = session.oracleGroup, OracleRosterContract.groupLaneCounts.contains(group.members.count) else { return false }
        let ids = Set(group.members.map(\.chatID))
        guard ids.count == group.members.count, ids.contains(session.id) else { return false }
        if session.agentModeSessionID == nil, session.agentModeRunID == nil {
            return true
        }
        return session.agentModeSessionID == agentID && (agentID != nil || session.agentModeRunID == runID)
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

        func isUnownedLegacy(_ session: ChatSession) -> Bool {
            session.agentModeSessionID == nil && session.agentModeRunID == nil
        }
        func matchesAgent(_ session: ChatSession) -> Bool {
            guard let activeAgentSessionID else { return true }
            return session.agentModeSessionID == activeAgentSessionID
        }

        if let activeRunID {
            let exactRunMatches = renderable.filter { matchesAgent($0) && $0.agentModeRunID == activeRunID }
            if !exactRunMatches.isEmpty {
                return exactRunMatches
            }

            let sameAgentLegacyRunMatches = renderable.filter { matchesAgent($0) && $0.agentModeSessionID != nil && $0.agentModeRunID == nil }
            if !sameAgentLegacyRunMatches.isEmpty {
                return sameAgentLegacyRunMatches
            }

            // A new process run must not hide completed Oracle results from the same agent session.
        }

        if let activeAgentSessionID {
            let sameAgentMatches = renderable.filter { $0.agentModeSessionID == activeAgentSessionID }
            if !sameAgentMatches.isEmpty {
                return sameAgentMatches
            }
        }

        return renderable.filter(isUnownedLegacy)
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

    private static func primaryChat(for chat: ChatSession?, in sessions: [ChatSession]) -> ChatSession? {
        guard let group = chat?.oracleGroup, let id = group.members.first?.chatID else { return chat }
        return sessions.first {
            $0.id == id && $0.oracleGroup == group && $0.agentModeRunID == chat?.agentModeRunID
        } ?? chat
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
        if isExplicit {
            guard let currentSessionID,
                  sameWorkspaceSessions.contains(where: { $0.id == currentSessionID })
            else {
                return nil
            }
            return currentSessionID
        }

        if let currentSessionID,
           sameWorkspaceEligibleSessions.contains(where: { $0.id == currentSessionID })
        {
            return currentSessionID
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

    private struct PopoverPresentation: Identifiable {
        /// Identifies the open request; bump the generation whenever the session or policy changes
        let id: UInt64
        let sessionID: UUID
        let isExplicit: Bool
        let actionPolicy: ChatTranscriptActionPolicy
    }

    @State private var presentedPopover: PopoverPresentation?
    @State private var autoScrollEnabled = false
    @State private var openRequestGeneration: UInt64 = 0
    @ObservedObject private var fontScale = FontScaleManager.shared
    private var fontPreset: FontScalePreset {
        fontScale.preset
    }

    private var eligibleTabSessions: [ChatSession] {
        guard let tabID = currentTabID else { return [] }
        return AgentOraclePillLogic.eligibleSessions(
            sessions: oracleViewModel.sessions(forTabID: tabID).filter {
                $0.oracleGroup == nil || $0.workspaceID == oracleViewModel.workspaceManager.activeWorkspaceID
            },
            streamingSessionIDs: oracleViewModel.streamingSessions,
            liveMessageCount: { oracleViewModel.liveMessageCount(for: $0) },
            activeAgentSessionID: activeAgentSessionID,
            activeRunID: activeRunID
        )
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

    private func presentedSession(for presentation: PopoverPresentation) -> ChatSession? {
        guard let tabID = currentTabID else { return nil }
        return oracleViewModel.sessions(forTabID: tabID).first { $0.id == presentation.sessionID }
    }

    private func isPresentedSessionStreaming(_ presentation: PopoverPresentation) -> Bool {
        oracleViewModel.streamingSessions.contains(presentation.sessionID)
    }

    private func popoverSubtitle(_ presentation: PopoverPresentation) -> String {
        guard let session = presentedSession(for: presentation) else { return "Latest tab chat" }
        if session.id == latestTabSession?.id {
            return "Latest tab chat"
        }
        return session.name
    }

    var pillLabel: String {
        guard let group = latestTabSession?.oracleGroup else { return "Oracle" }
        return "Oracles · \(group.members.count)"
    }

    var body: some View {
        #if DEBUG
            let _ = AgentModePerfDiagnostics.increment("ui.body.statusPills.oracle")
        #endif
        Group {
            if latestTabSession != nil {
                let cornerRadius = AgentPillMetrics.cornerRadius()
                Button {
                    openPopover(chatID: nil)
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
            openLatestStreamingPopover()
        }
        .popover(item: $presentedPopover, arrowEdge: .bottom) { presentation in
            oraclePopoverContent(presentation)
        }
        .onChange(of: currentTabID) { _, _ in
            openRequestGeneration &+= 1
            reconcilePresentedSession()
        }
        .onReceive(oracleViewModel.workspaceManager.$activeWorkspaceID) { _ in
            openRequestGeneration &+= 1
            if presentedPopover?.isExplicit == true {
                presentedPopover = nil
            } else {
                reconcilePresentedSession()
            }
        }
        .onChange(of: activeAgentSessionID) { _, _ in
            reconcilePresentedSession()
        }
        .onChange(of: activeRunID) { _, _ in
            reconcilePresentedSession()
        }
    }

    @ViewBuilder
    private func oraclePopoverContent(_ presentation: PopoverPresentation) -> some View {
        // Keep the popover size independent of line wrapping in the streaming answer.
        let popoverWidth = fontPreset.scaledClamped(800, max: 1040)
        let popoverHeight = fontPreset.scaledClamped(580, max: 760)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Oracle")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 13, weight: .semibold))
                if isPresentedSessionStreaming(presentation) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                }
                Spacer()
                Text(popoverSubtitle(presentation))
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if presentedSession(for: presentation)?.oracleGroup != nil {
                laneButtons(for: presentation.sessionID)
            }

            ChatMessagesView(
                viewModel: oracleViewModel,
                autoScrollEnabled: $autoScrollEnabled,
                bottomOcclusion: 0,
                showsScrollControls: true,
                autoScrollOnAppear: true,
                sessionIDOverride: presentation.sessionID,
                actionPolicy: presentedSession(for: presentation)?.oracleGroup != nil && presentation.sessionID != oracleViewModel.currentSessionID
                    ? .nonMutating : presentation.actionPolicy
            )
            .id(presentation.sessionID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(14)
        .frame(width: popoverWidth, height: popoverHeight)
    }

    func laneButtons(for sessionID: UUID) -> LaneButtons {
        LaneButtons(oracle: oracleViewModel, anchorID: sessionID, tabID: currentTabID, agentID: activeAgentSessionID, runID: activeRunID) { id in
            openPopover(
                chatID: id.uuidString, workspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
                presentation: .generatedAnswerReadOnly
            )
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
        }

        var lanes: [Lane] {
            guard let tabID, let anchor = oracle.sessions.first(where: { $0.id == anchorID }),
                  OracleViewModel.sessionBelongsToResolvedTab(anchor, tabID: tabID),
                  AgentOraclePillLogic.isGroupAnchor(anchor, agentID: agentID, runID: runID),
                  let group = anchor.oracleGroup,
                  let workspaceID = oracle.workspaceManager.activeWorkspaceID, anchor.workspaceID == workspaceID else { return [] }
            // History can belong to an earlier run. Every sibling must match that run exactly.
            return group.members.enumerated().compactMap { index, member in
                guard let chat = oracle.sessions.first(where: { $0.id == member.chatID }),
                      chat.oracleGroup == group, chat.workspaceID == workspaceID,
                      OracleViewModel.sessionBelongsToResolvedTab(chat, tabID: tabID),
                      chat.agentModeSessionID == anchor.agentModeSessionID,
                      chat.agentModeRunID == anchor.agentModeRunID else { return nil }
                let outcome = oracle.latestOracleLaneOutcome(for: chat)
                let model = outcome?.answerMessageID.flatMap { oracle.oracleAnswerModel($0, in: chat) }
                let status: String = if let answering = oracle.answeringOracleLanes[group.groupID] {
                    answering.contains(chat.id) ? "answering" : "Settled · awaiting group"
                } else if let outcome {
                    outcome.status == .failed ? "failed" + (outcome.message.map { ": \($0)" } ?? "") : outcome.status.rawValue
                } else {
                    "No result saved"
                }
                return Lane(id: chat.id, name: OracleRosterContract.displayLabel(laneIndex: index), model: model ?? member.modelRaw, status: status)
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
                            Text(lane.status).frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .tint(lane.id == anchorID ? Color.accentColor : Color.secondary)
                    .hoverTooltip(description, .top)
                    .accessibilityLabel(description)
                }
            }
        }
    }

    private func reconcilePresentedSession() {
        guard let presentation = presentedPopover else { return }
        let sameTabSessions = currentTabID.map { oracleViewModel.sessions(forTabID: $0) } ?? []
        let resolvedID = AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: presentation.sessionID,
            isExplicit: presentation.isExplicit,
            currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
            sameTabSessions: sameTabSessions,
            eligibleSessions: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        )
        guard let resolvedID else {
            presentedPopover = nil
            return
        }
        guard resolvedID != presentation.sessionID else { return }
        openRequestGeneration &+= 1
        present(
            sessionID: resolvedID,
            isExplicit: presentation.isExplicit,
            actionPolicy: presentation.actionPolicy,
            generation: openRequestGeneration
        )
    }

    private func present(
        sessionID: UUID,
        isExplicit: Bool,
        actionPolicy: ChatTranscriptActionPolicy,
        generation: UInt64
    ) {
        presentedPopover = PopoverPresentation(
            id: generation,
            sessionID: sessionID,
            isExplicit: isExplicit,
            actionPolicy: actionPolicy
        )
    }

    private func openLatestStreamingPopover() {
        guard let target = AgentOraclePillLogic.latestStreamingSession(
            in: eligibleTabSessions,
            streamingSessionIDs: oracleViewModel.streamingSessions
        ) else { return }
        openRequestGeneration &+= 1
        present(
            sessionID: target.id,
            isExplicit: false,
            actionPolicy: .standard,
            generation: openRequestGeneration
        )
    }

    private func openPopover(
        chatID: String?,
        workspaceID: UUID? = nil,
        presentation: AgentOraclePopoverPresentation = .standard
    ) {
        guard let tabID = currentTabID else { return }
        openRequestGeneration &+= 1
        let generation = openRequestGeneration

        guard let chatID else {
            guard let target = latestTabSession else { return }
            present(
                sessionID: target.id,
                isExplicit: false,
                actionPolicy: .standard,
                generation: generation
            )
            return
        }

        presentedPopover = nil
        guard let workspaceID,
              let request = AgentOraclePillLogic.explicitOpenRequest(
                  chatID: chatID,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  generation: generation,
                  presentation: presentation
              ) else { return }

        Task { @MainActor in
            guard let target = await oracleViewModel.resolveExactSessionForPopover(
                      chatID: request.chatID,
                      workspaceID: request.workspaceID,
                      tabID: request.tabID
                  ),
                  AgentOraclePillLogic.shouldPresent(
                      session: target,
                      for: request,
                      currentGeneration: openRequestGeneration,
                      currentWorkspaceID: oracleViewModel.workspaceManager.activeWorkspaceID,
                      currentTabID: currentTabID
                  )
            else { return }

            present(
                sessionID: target.id,
                isExplicit: true,
                actionPolicy: AgentOraclePillLogic.transcriptActionPolicy(for: request.presentation),
                generation: request.generation
            )
        }
    }
}
