import Foundation

struct MCPMutationRetryableFailure: Error, Equatable {
    let errorCode: String
    let errorMessage: String
    let retryable: Bool
    let retryAfterMilliseconds: Int?
    let suggestion: String

    static let retryDelayMilliseconds = 1000

    static func unavailableWorktree(_ diagnostic: MCPUnavailableWorktreeDiagnostic) -> MCPMutationRetryableFailure {
        MCPMutationRetryableFailure(
            errorCode: "worktree_scope_unavailable",
            errorMessage: "\(diagnostic.summary) No filesystem mutation was started.",
            retryable: false,
            retryAfterMilliseconds: nil,
            suggestion: diagnostic.recovery
        )
    }

    /// The refusal for a client that has to bind its tab again, or nil when its binding isn't outdated.
    @MainActor
    private static func outdatedBinding(
        for snapshot: MCPServerViewModel.TabContextSnapshot,
        workspaceManager: WorkspaceManagerViewModel?
    ) -> MCPMutationRetryableFailure? {
        guard let failure = MCPServerViewModel.outdatedBindingFailure(for: snapshot, workspaceManager: workspaceManager),
              let refusal = failure.refusal
        else { return nil }
        return MCPMutationRetryableFailure(
            errorCode: failure.errorCode,
            errorMessage: refusal.summary,
            retryable: failure.retryable,
            retryAfterMilliseconds: failure.retryAfterMilliseconds,
            suggestion: refusal.recovery
        )
    }

    static func worktreeScopeUnavailable(missingPhysicalRootPaths: [String]) -> MCPMutationRetryableFailure {
        let message: String
        if missingPhysicalRootPaths.isEmpty {
            message = "The Agent session worktree scope is unavailable. The mutation stopped before path translation rather than falling back to the canonical checkout."
        } else {
            let count = missingPhysicalRootPaths.count
            let noun = count == 1 ? "worktree root is" : "worktree roots are"
            message = "The bound physical \(noun) unavailable. The mutation stopped before path translation rather than falling back to the canonical checkout."
        }
        return MCPMutationRetryableFailure(
            errorCode: "worktree_scope_unavailable",
            errorMessage: message,
            retryable: true,
            retryAfterMilliseconds: retryDelayMilliseconds,
            suggestion: "Retry after the suggested delay. If the worktree remains unavailable, restore it or rebind the Agent session to an available worktree."
        )
    }

    static func workspaceFreshnessUnavailable() -> MCPMutationRetryableFailure {
        MCPMutationRetryableFailure(
            errorCode: "workspace_freshness_timeout",
            errorMessage: "Workspace file ingress did not become fresh before mutation. No filesystem mutation was started.",
            retryable: true,
            retryAfterMilliseconds: retryDelayMilliseconds,
            suggestion: "Retry after the suggested delay. This failure occurred before mutation, so replay is safe."
        )
    }

    static func applyEditsReadBusy() -> MCPMutationRetryableFailure {
        MCPMutationRetryableFailure(
            errorCode: "apply_edits_read_busy",
            errorMessage: "A previous read of the file is still settling, so apply_edits could not read the file before its preview deadline. No filesystem mutation was started.",
            retryable: true,
            retryAfterMilliseconds: retryDelayMilliseconds,
            suggestion: "Retry after the suggested delay. The previous read will release its capacity when it finishes."
        )
    }

    static func worktreeScopeHydrating() -> MCPMutationRetryableFailure {
        MCPMutationRetryableFailure(
            errorCode: "worktree_scope_hydrating",
            errorMessage: "The inactive Agent tab's worktree scope is still being restored. No filesystem mutation was started.",
            retryable: true,
            retryAfterMilliseconds: retryDelayMilliseconds,
            suggestion: "Retry after the suggested delay. This failure occurred before mutation, so replay is safe."
        )
    }

    /// Refuses a mutation whose file access is unavailable. An outdated binding and a
    /// worktree binding whose folder is confirmed missing each get a detailed, non-retryable refusal;
    /// a tab whose Agent session is still loading and every other cause get a retryable one. A usable
    /// scope returns `nil` without any extra directory check.
    @MainActor
    static func mutationScopeFailure(
        for lookupContext: WorkspaceLookupContext,
        routedSnapshot: MCPServerViewModel.TabContextSnapshot,
        workspaceManager: WorkspaceManagerViewModel?,
        store: WorkspaceFileContextStore
    ) async -> MCPMutationRetryableFailure? {
        let isClosed = lookupContext == AgentWorkspaceLookupContextResolver.failClosedLookupContext
        if isClosed, let failure = outdatedBinding(for: routedSnapshot, workspaceManager: workspaceManager) {
            return failure
        }
        if routedSnapshot.activeAgentSessionID != nil, case .unhydrated = routedSnapshot.worktreeBindingState {
            return .worktreeScopeHydrating()
        }
        if isClosed {
            return unavailableWorktreeFailure(bindings: routedSnapshot.worktreeBindings, routedSnapshot: routedSnapshot)
                ?? .worktreeScopeUnavailable(missingPhysicalRootPaths: [])
        }
        switch await store.rootScopeAvailability(lookupContext.rootScope) {
        case .available:
            return nil
        case let .sessionWorktreeUnavailable(missingPhysicalRootPaths):
            let bindings = lookupContext.bindingProjection?.boundRootsForMetadata.map(\.binding)
                ?? routedSnapshot.worktreeBindings
            return unavailableWorktreeFailure(bindings: bindings, routedSnapshot: routedSnapshot)
                ?? .worktreeScopeUnavailable(missingPhysicalRootPaths: missingPhysicalRootPaths)
        }
    }

    private static func unavailableWorktreeFailure(
        bindings: [AgentSessionWorktreeBinding],
        routedSnapshot: MCPServerViewModel.TabContextSnapshot
    ) -> MCPMutationRetryableFailure? {
        MCPUnavailableWorktreeDiagnostic.classify(bindings).map { diagnostic in
            .unavailableWorktree(diagnostic.attachingRouteContext(from: routedSnapshot))
        }
    }
}

extension ToolResultDTOs.FileActionReply {
    static func retryableFailure(
        action: String,
        path: String,
        newPath: String?,
        failure: MCPMutationRetryableFailure
    ) -> ToolResultDTOs.FileActionReply {
        ToolResultDTOs.FileActionReply(
            status: "failed",
            action: action,
            path: path,
            newPath: newPath,
            warning: nil,
            errorMessage: failure.errorMessage,
            errorCode: failure.errorCode,
            retryable: failure.retryable,
            retryAfterMilliseconds: failure.retryAfterMilliseconds,
            suggestion: failure.suggestion
        )
    }
}
