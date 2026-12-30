import Foundation

@MainActor
final class ChatWorkspaceSwitchSessionProvider: WorkspaceSwitchSessionProvider {
    private weak var workspaceManager: WorkspaceManagerViewModel?
    private weak var oracleViewModel: OracleViewModel?

    init(workspaceManager: WorkspaceManagerViewModel, oracleViewModel: OracleViewModel) {
        self.workspaceManager = workspaceManager
        self.oracleViewModel = oracleViewModel
    }

    func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
        let count = activeChatCount()
        guard count > 0 else { return [] }
        return [WorkspaceSwitchSessionItem(
            id: "chat",
            count: count,
            singularLabel: "active chat session",
            pluralLabel: "active chat sessions"
        )]
    }

    func cancelSwitchSessions() async {
        guard let workspaceManager, let oracleViewModel, activeChatCount() > 0 else { return }

        await oracleViewModel.cancelAllActiveSessionStreams()
        guard !oracleViewModel.isAnySessionStreaming else { return }
        workspaceManager.setActiveChatTabs([])
        workspaceManager.isChatBusy = false
    }

    private func activeChatCount() -> Int {
        guard let workspaceManager else { return 0 }
        return max(workspaceManager.tabsWithActiveChat.count, workspaceManager.isChatBusy ? 1 : 0)
    }
}

@MainActor
final class ContextBuilderWorkspaceSwitchSessionProvider: WorkspaceSwitchSessionProvider {
    private weak var contextBuilderAgentViewModel: ContextBuilderAgentViewModel?

    init(contextBuilderAgentViewModel: ContextBuilderAgentViewModel) {
        self.contextBuilderAgentViewModel = contextBuilderAgentViewModel
    }

    func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
        let count = activeContextBuilderCount()
        guard count > 0 else { return [] }
        return [WorkspaceSwitchSessionItem(
            id: "context-builder",
            count: count,
            singularLabel: "active context builder session",
            pluralLabel: "active context builder sessions"
        )]
    }

    func cancelSwitchSessions() async {
        await contextBuilderAgentViewModel?.cancelAllActiveRuns()
    }

    private func activeContextBuilderCount() -> Int {
        let contextBuilderTabs = contextBuilderAgentViewModel?.tabsWithActiveContextBuilderRun ?? []
        let planTabs = contextBuilderAgentViewModel?.tabsWithActivePlanGeneration ?? []
        return contextBuilderTabs.union(planTabs).count
    }
}

@MainActor
final class AgentModeWorkspaceSwitchSessionProvider: WorkspaceSwitchSessionProvider {
    private weak var agentModeViewModel: AgentModeViewModel?

    init(agentModeViewModel: AgentModeViewModel) {
        self.agentModeViewModel = agentModeViewModel
    }

    private var tabsWithWork: Set<UUID> {
        guard let agentModeViewModel else { return [] }
        var tabs = agentModeViewModel.tabsWithActiveAgentRun
        for session in agentModeViewModel.sessions.values {
            // A first send can mark two tabs as preparing a worktree. Only the source owns the send.
            if session.hasPendingStartup || session.activeRunOwnership != nil
                || (session.selectedAgent == .codexExec && session.hasCodexSendInFlight)
                || (session.isPreparingInitialWorktree && session.isComposerSubmissionInFlight)
            {
                tabs.insert(session.tabID)
            }
        }
        return tabs
    }

    func switchSessionItems() -> [WorkspaceSwitchSessionItem] {
        let count = tabsWithWork.count
        guard count > 0 else { return [] }
        return [WorkspaceSwitchSessionItem(
            id: "agent-mode",
            count: count,
            singularLabel: "active agent session",
            pluralLabel: "active agent sessions"
        )]
    }

    func cancelSwitchSessions() async {
        guard let agentModeViewModel else { return }
        for tabID in tabsWithWork {
            guard let session = agentModeViewModel.sessions[tabID] else { continue }
            if session.isPreparingInitialWorktree, let attempt = session.activeComposerSubmitAttempt {
                // The send checks its claim again when worktree creation finishes.
                agentModeViewModel.releaseComposerSubmitClaim(.init(
                    attempt: attempt,
                    sourceSession: session,
                    draftMutationGeneration: session.draftMutationGeneration
                ))
            } else if session.runState.isTerminalForCommit, !session.hasPendingStartup,
                      session.activeRunOwnership == nil, session.hasCodexSendInFlight
            {
                // Cancelling the finished turn would wait for publication and let the next turn start.
                agentModeViewModel.codexCoordinator.returnMessagesBeforeDrop(session)
            } else {
                await agentModeViewModel.cancelAgentRun(tabID: tabID, completion: .terminalPublished)
            }
        }
    }
}
