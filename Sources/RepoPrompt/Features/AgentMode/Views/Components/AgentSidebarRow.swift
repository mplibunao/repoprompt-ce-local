import SwiftUI

/// Compare what the row shows and what its commands need. Search terms and dates only affect the list.
struct AgentSidebarRowModel: Equatable {
    let tabID: UUID
    let stashedTabID: UUID?
    let sessionID: UUID?
    let workspaceID: UUID?
    let title: String
    let isActive: Bool
    let isPinned: Bool
    let isMCPControlled: Bool
    let runState: AgentSessionRunState
    let attentionRunState: AgentSessionRunState?
    /// Only the start time, which doesn't change during a run, so a passing minute redraws only the minutes.
    let activitySignal: TabActivity.Signal?
    let worktree: AgentWorktreeIndicator?
    let worktreeMergeAttention: AgentWorktreeMergeAttention?
    let threadDepth: Int
    let threadKey: AgentSidebarThreadKey?
    let hasThreadChildren: Bool
    let isThreadCollapsed: Bool
    let hiddenThreadDescendantCount: Int
    let hiddenThreadDescendantAttentionCount: Int
    let canStash: Bool
    let isSelected: Bool
    let showsSelectionPresentation: Bool
    let isInteractionEnabled: Bool
    let commandProgressKind: AgentSidebarBulkActionKind?

    var identity: AgentSidebarSelectionIdentity {
        if let stashedTabID {
            return .archived(stashedTabID: stashedTabID, tabID: tabID)
        }
        return .active(tabID: tabID)
    }

    static func active(
        session: AgentModeViewModel.SidebarSession,
        workspaceID: UUID?,
        isActive: Bool,
        rowState: TabActivityRowState,
        selectionState: AgentSidebarSelectionState
    ) -> Self {
        let identity = AgentSidebarSelectionIdentity.active(tabID: session.tabID)
        return Self(
            tabID: session.tabID,
            stashedTabID: nil,
            sessionID: session.sessionID,
            workspaceID: workspaceID,
            title: session.title,
            isActive: isActive,
            isPinned: session.isPinned,
            isMCPControlled: session.isMCPControlled,
            runState: rowState.runState,
            attentionRunState: rowState.attention,
            activitySignal: rowState.signal,
            worktree: session.worktree,
            worktreeMergeAttention: session.worktreeMergeAttention,
            threadDepth: session.depth,
            threadKey: session.threadKey,
            hasThreadChildren: session.hasThreadChildren,
            isThreadCollapsed: session.isThreadCollapsed,
            hiddenThreadDescendantCount: session.hiddenThreadDescendantCount,
            hiddenThreadDescendantAttentionCount: session.hiddenThreadDescendantAttentionCount,
            canStash: session.canStash,
            isSelected: selectionState.selectedIdentities.contains(identity),
            showsSelectionPresentation: selectionState.showsSelectionPresentation,
            isInteractionEnabled: !selectionState.isMutationInFlight,
            commandProgressKind: selectionState.commandRowProgressOperation(
                for: identity,
                workspaceID: workspaceID
            )?.kind
        )
    }

    static func archived(
        stashed: StashedTab,
        sessionID: UUID?,
        workspaceID: UUID?,
        selectionState: AgentSidebarSelectionState
    ) -> Self {
        let identity = AgentSidebarSelectionIdentity.archived(
            stashedTabID: stashed.id,
            tabID: stashed.tab.id
        )
        return Self(
            tabID: stashed.tab.id,
            stashedTabID: stashed.id,
            sessionID: sessionID,
            workspaceID: workspaceID,
            title: stashed.tab.name,
            isActive: false,
            isPinned: stashed.tab.isPinned,
            isMCPControlled: false,
            runState: .idle,
            attentionRunState: nil,
            activitySignal: nil,
            worktree: nil,
            worktreeMergeAttention: nil,
            threadDepth: 0,
            threadKey: nil,
            hasThreadChildren: false,
            isThreadCollapsed: false,
            hiddenThreadDescendantCount: 0,
            hiddenThreadDescendantAttentionCount: 0,
            canStash: false,
            isSelected: selectionState.selectedIdentities.contains(identity),
            showsSelectionPresentation: selectionState.showsSelectionPresentation,
            isInteractionEnabled: !selectionState.isMutationInFlight,
            commandProgressKind: selectionState.commandRowProgressOperation(
                for: identity,
                workspaceID: workspaceID
            )?.kind
        )
    }
}

#if DEBUG
    @MainActor
    enum AgentSidebarRowRenderProbe {
        static var onActiveRows: (([AgentSidebarRenderedActiveRow]) -> Void)?
        static var onActiveRowBody: ((AgentSidebarRowModel, AgentSessionRow) -> Void)?
    }
#endif

/// SwiftUI can reuse a row's closures after a reorder. Read the order from this list at click time.
@MainActor
final class AgentSidebarRowActions {
    private weak var agentModeVM: AgentModeViewModel?
    private weak var promptManager: PromptViewModel?
    private(set) var projection: AgentModeViewModel.SidebarListProjection?

    func bind(agentModeVM: AgentModeViewModel, promptManager: PromptViewModel, projection: AgentModeViewModel.SidebarListProjection) {
        self.agentModeVM = agentModeVM
        self.promptManager = promptManager
        self.projection = projection
    }

    func isCurrent(_ model: AgentSidebarRowModel) -> Bool {
        agentModeVM?.sidebarRowIsCurrent(model.identity, workspaceID: model.workspaceID, sessionID: model.sessionID) == true
    }

    private func refreshIfStale(_ model: AgentSidebarRowModel, warn: Bool) -> Bool {
        guard !isCurrent(model) else { return false }
        if let workspace = agentModeVM?.workspaceManager?.activeWorkspace, workspace.id == model.workspaceID {
            promptManager?.loadComposeTabsFromWorkspace(workspace)
            if warn {
                agentModeVM?.ui.sessionSidebar.showStaleChatNotice()
            }
        }
        return true
    }

    func handleSelectionGesture(
        _ gesture: AgentSidebarSelectionGesture,
        for model: AgentSidebarRowModel
    ) -> AgentSidebarSelectionGestureDisposition {
        guard let agentModeVM, let projection else { return .ignored }
        let activates = gesture == .primary && !agentModeVM.ui.sessionSidebar.selectionState.showsSelectionPresentation
        let restoring = activates && model.stashedTabID != nil
        if refreshIfStale(model, warn: restoring), !activates || restoring {
            return .ignored
        }
        return agentModeVM.handleSidebarSelectionGesture(
            gesture,
            identity: model.identity,
            projection: projection,
            workspaceID: model.workspaceID
        )
    }

    func select(_ model: AgentSidebarRowModel) {
        guard let agentModeVM, let promptManager else { return }
        Task {
            guard agentModeVM.workspaceManager?.activeWorkspaceID == model.workspaceID else { return }
            await promptManager.switchComposeTab(model.tabID)
        }
    }

    func toggleThreadDisclosure(for model: AgentSidebarRowModel) {
        guard model.hasThreadChildren, let threadKey = model.threadKey, isCurrent(model) else { return }
        agentModeVM?.setSidebarThreadCollapsed(!model.isThreadCollapsed, for: threadKey)
    }

    func togglePin(for model: AgentSidebarRowModel) {
        performSingleActiveBulkAction(model.isPinned ? .unpin : .pin, for: model)
    }

    func stash(_ model: AgentSidebarRowModel) {
        performSingleActiveBulkAction(.stash, for: model)
    }

    func deleteActive(_ model: AgentSidebarRowModel) {
        guard let workspaceID = model.workspaceID, let agentModeVM,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
        else { return }
        #if DEBUG
            agentModeVM.debugBeginSidebarDeleteRequest(
                tabID: model.tabID,
                source: "AgentSessionsSidebarView.rowDelete",
                reason: "row_delete_confirmation"
            )
        #endif
        performSingleActiveBulkAction(.delete, for: model)
    }

    func rename(_ model: AgentSidebarRowModel, to newName: String) {
        guard let workspaceID = model.workspaceID, let agentModeVM,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID),
              !refreshIfStale(model, warn: true) else { return }
        agentModeVM.renameSession(tabID: model.tabID, to: newName)
    }

    func dismissAttention(for model: AgentSidebarRowModel) {
        guard let agentModeVM, isCurrent(model) else { return }
        agentModeVM.dismissSidebarRunAttention(tabID: model.tabID)
    }

    func restoreArchived(_ model: AgentSidebarRowModel) {
        guard let agentModeVM, let promptManager,
              let workspaceID = model.workspaceID,
              let stashedTabID = model.stashedTabID
        else { return }
        Task {
            guard agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID), !refreshIfStale(model, warn: true) else { return }
            await promptManager.unstashTab(stashedTabID)
        }
    }

    func deleteArchived(_ model: AgentSidebarRowModel) {
        guard let workspaceID = model.workspaceID,
              let stashedTabID = model.stashedTabID,
              let agentModeVM,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
        else { return }
        let target = PromptViewModel.ArchivedTabMutationTarget(
            stashedTabID: stashedTabID,
            tabID: model.tabID
        )
        performBulkAction(
            .delete,
            origin: .command,
            commandProgressPlacement: .row,
            targets: .init(
                workspaceID: workspaceID,
                activeDeleteTabIDs: [],
                archivedDeleteTargets: [target],
                stashTabIDs: [],
                pinTabIDs: [],
                unpinTabIDs: [],
                sessionIDs: [model.identity: model.sessionID]
            )
        )
    }

    private func performSingleActiveBulkAction(
        _ action: AgentSidebarBulkActionKind,
        for model: AgentSidebarRowModel
    ) {
        guard let workspaceID = model.workspaceID else { return }
        let tabID = model.tabID
        performBulkAction(action, origin: .command, commandProgressPlacement: .row, targets: .init(
            workspaceID: workspaceID,
            activeDeleteTabIDs: action == .delete ? [tabID] : [],
            archivedDeleteTargets: [],
            stashTabIDs: action == .stash ? [tabID] : [],
            pinTabIDs: action == .pin ? [tabID] : [],
            unpinTabIDs: action == .unpin ? [tabID] : [],
            sessionIDs: [model.identity: model.sessionID]
        ))
    }

    func performBulkAction(
        _ action: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin,
        commandProgressPlacement: AgentSidebarCommandProgressPlacement?,
        targets: AgentModeViewModel.SidebarBulkMutationTargets
    ) {
        guard let agentModeVM, let promptManager else { return }
        Task {
            await agentModeVM.performSidebarBulkAction(
                action,
                origin: origin,
                commandProgressPlacement: commandProgressPlacement,
                targets: targets,
                promptManager: promptManager
            )
        }
    }
}

struct AgentSidebarActiveRow: View, Equatable {
    let model: AgentSidebarRowModel
    let actions: AgentSidebarRowActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model && lhs.actions === rhs.actions
    }

    var body: some View {
        #if DEBUG
            let _ = AgentModePerfDiagnostics.increment("ui.body.agentSidebarRow")
        #endif
        let model = model
        let actions = actions
        let row = AgentSessionRow(
            title: model.title,
            isActive: model.isActive,
            isPinned: model.isPinned,
            isMCPControlled: model.isMCPControlled,
            runState: model.runState,
            attentionRunState: model.attentionRunState,
            activitySignal: model.activitySignal,
            worktree: model.worktree,
            worktreeMergeAttention: model.worktreeMergeAttention,
            threadDepth: model.threadDepth,
            hasThreadChildren: model.hasThreadChildren,
            isThreadCollapsed: model.isThreadCollapsed,
            hiddenThreadDescendantCount: model.hiddenThreadDescendantCount,
            hiddenThreadDescendantAttentionCount: model.hiddenThreadDescendantAttentionCount,
            onToggleThreadCollapse: model.hasThreadChildren
                ? { actions.toggleThreadDisclosure(for: model) }
                : nil,
            isSelected: model.isSelected,
            showsSelectionPresentation: model.showsSelectionPresentation,
            isInteractionEnabled: model.isInteractionEnabled,
            commandProgressKind: model.commandProgressKind,
            onSelectionGesture: { gesture in
                actions.handleSelectionGesture(gesture, for: model)
            },
            onSelect: { actions.select(model) },
            onTogglePin: { actions.togglePin(for: model) },
            onStash: model.canStash ? { actions.stash(model) } : nil,
            onDelete: { actions.deleteActive(model) },
            onRename: { newName in actions.rename(model, to: newName) },
            onDismissAttention: { actions.dismissAttention(for: model) },
            sessionIDCopyAction: .systemClipboard(sessionID: model.sessionID) { actions.isCurrent(model) }
        )
        #if DEBUG
            AgentSidebarRowRenderProbe.onActiveRowBody?(model, row)
        #endif
        // A new chat in this tab must dismiss the old chat's editor and confirmation.
        return row.id(model.sessionID)
    }
}

/// The archived row reads only the name and pin from `stashed`. Both take part in model equality.
struct AgentSidebarArchivedRow: View, Equatable {
    let model: AgentSidebarRowModel
    let stashed: StashedTab
    let actions: AgentSidebarRowActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model && lhs.actions === rhs.actions
    }

    var body: some View {
        #if DEBUG
            let _ = AgentModePerfDiagnostics.increment("ui.body.agentSidebarRow")
        #endif
        let model = model
        let actions = actions
        AgentStashedSessionRow(
            stashed: stashed,
            isSelected: model.isSelected,
            showsSelectionPresentation: model.showsSelectionPresentation,
            isInteractionEnabled: model.isInteractionEnabled,
            commandProgressKind: model.commandProgressKind,
            onSelectionGesture: { gesture in
                actions.handleSelectionGesture(gesture, for: model)
            },
            onRestore: { actions.restoreArchived(model) },
            onDelete: { actions.deleteArchived(model) },
            sessionIDCopyAction: .systemClipboard(sessionID: model.sessionID) { actions.isCurrent(model) }
        )
        .id(model.sessionID)
    }
}
