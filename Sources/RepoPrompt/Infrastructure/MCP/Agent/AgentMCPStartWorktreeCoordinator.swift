import Foundation
import MCP

@MainActor
struct AgentMCPStartWorktreeCoordinator {
    typealias TransitionObserver = @MainActor @Sendable (
        _ sessionID: UUID,
        _ bindings: [AgentSessionWorktreeBinding],
        _ startupContext: WorktreeStartupContext?,
        _ initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint]
    ) throws -> Void
    typealias PreBindingCommitObserver = @MainActor () async -> Void

    struct Request {
        enum Mode: Equatable {
            case none
            case existing(selector: String)
            case create
        }

        static let argumentKeys = MCPWorktreeArgumentName.all

        let mode: Mode
        let repoRoot: String?
        let branch: String?
        let baseRef: String?
        let path: URL?
        let label: String?
        let color: String?
        let allowExternalPath: Bool
        let inheritParentWorktreeBindings: Bool

        var hasExplicitWorktreeArgs: Bool {
            switch mode {
            case .none:
                false
            case .existing, .create:
                true
            }
        }
    }

    /// A worktree that a start created.
    struct CreatedWorktree {
        let worktreeID: String
        let path: String
        let branch: String?
        let repo: GitRepoDescriptor
        let visibleRoots: [WorkspaceRootRef]
    }

    private struct RepositoryContext {
        let repo: GitRepoDescriptor
        let visibleRoots: [WorkspaceRootRef]
        let logicalRoot: WorkspaceRootRef
    }

    let operationName: String
    let vcsService: VCSService
    let gitTargetResolver: GitRepoTargetResolver
    private let transitionObserver: TransitionObserver?
    private let preBindingCommitObserver: PreBindingCommitObserver?

    init(
        operationName: String,
        vcsService: VCSService,
        gitTargetResolver: GitRepoTargetResolver,
        transitionObserver: TransitionObserver? = nil,
        preBindingCommitObserver: PreBindingCommitObserver? = nil
    ) {
        self.operationName = operationName
        self.vcsService = vcsService
        self.gitTargetResolver = gitTargetResolver
        self.transitionObserver = transitionObserver
        self.preBindingCommitObserver = preBindingCommitObserver
    }

    func containsArguments(_ args: [String: Value]) -> Bool {
        Request.argumentKeys.contains { args[$0] != nil }
    }

    func parseRequest(args: [String: Value]) throws -> Request {
        let worktree = AgentMCPToolHelpers.normalizedString(args["worktree"])
        let worktreeID = AgentMCPToolHelpers.normalizedString(args["worktree_id"])
        let create = AgentMCPToolHelpers.parseBool(args["worktree_create"]) ?? false
        if worktree != nil, worktreeID != nil {
            throw MCPError.invalidParams("worktree and worktree_id are mutually exclusive for \(operationName).")
        }
        if create, worktree != nil || worktreeID != nil {
            throw MCPError.invalidParams("worktree_create is mutually exclusive with worktree and worktree_id for \(operationName).")
        }
        let repoRoot = AgentMCPToolHelpers.normalizedString(args["worktree_repo_root"])
        let branch = AgentMCPToolHelpers.normalizedString(args["worktree_branch"])
        let baseRef = AgentMCPToolHelpers.normalizedString(args["worktree_base_ref"])
        let label = AgentMCPToolHelpers.normalizedString(args["worktree_label"])
        let color = AgentMCPToolHelpers.normalizedString(args["worktree_color"])
        let allowExternalPath = AgentMCPToolHelpers.parseBool(args["allow_external_worktree_path"]) ?? false
        let inheritParentWorktreeBindings = try parseOptionalBool(
            args["inherit_worktree"],
            name: "inherit_worktree"
        ) ?? true
        if let color, !GlobalSettingsStore.isValidWorktreeColorHex(color) {
            throw MCPError.invalidParams("worktree_color must be a valid #RRGGBB value.")
        }
        let path = try explicitWorktreePath(from: args["worktree_path"])
        let selector: String? = if let worktreeID {
            "@id:\(worktreeID)"
        } else {
            worktree
        }
        let mode: Request.Mode = if create {
            .create
        } else if let selector {
            .existing(selector: selector)
        } else {
            .none
        }
        if !create, path != nil {
            throw MCPError.invalidParams("worktree_path is only valid with worktree_create=true for \(operationName).")
        }
        if !create, branch != nil || baseRef != nil {
            throw MCPError.invalidParams("worktree_branch and worktree_base_ref are only valid with worktree_create=true for \(operationName).")
        }
        if !create, allowExternalPath {
            throw MCPError.invalidParams("allow_external_worktree_path is only valid with worktree_create=true for \(operationName).")
        }
        if case .none = mode,
           repoRoot != nil || label != nil || color != nil
        {
            throw MCPError.invalidParams("worktree_repo_root, worktree_label, and worktree_color require worktree, worktree_id, or worktree_create=true for \(operationName).")
        }
        return Request(
            mode: mode,
            repoRoot: repoRoot,
            branch: branch,
            baseRef: baseRef,
            path: path,
            label: label,
            color: color,
            allowExternalPath: allowExternalPath,
            inheritParentWorktreeBindings: inheritParentWorktreeBindings
        )
    }

    /// Returns the worktree only if this call created it, not one that existed before.
    @discardableResult
    func prepare(
        request: Request,
        target: AgentModeViewModel.MCPSessionTarget,
        targetWindow: WindowState,
        expectedWorkspaceID: UUID,
        startupContext: WorktreeStartupContext? = nil
    ) async throws -> CreatedWorktree? {
        guard let targetSessionID = target.sessionID else {
            throw MCPError.internalError("\(operationName) target did not resolve a session ID for worktree binding.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        try agentModeVM.requireCurrentMCPWorkspaceTarget(
            target,
            expectedWorkspaceID: expectedWorkspaceID
        )
        if let startupContext {
            guard startupContext.agentSessionID == targetSessionID else {
                throw MCPError.internalError("\(operationName) startup context does not belong to the target Agent session.")
            }
            WorktreeStartupInstrumentation.record(.worktreePreparationStarted, context: startupContext)
        }
        try Task.checkCancellation()
        var createdWorktree: CreatedWorktree?
        if request.hasExplicitWorktreeArgs {
            #if DEBUG
                var receiptCoordinatorDecision = startupContext.map { _ in
                    WorktreeStartupInstrumentation.ReceiptCoordinatorDecision()
                }
                var createdReceiptAttemptCorrelationID: UUID?
            #endif
            do {
                let context = try await resolveRepositoryContext(
                    request: request,
                    target: target,
                    targetWindow: targetWindow,
                    expectedWorkspaceID: expectedWorkspaceID
                )
                try validateRuntimeRoot(
                    context.logicalRoot,
                    targetWindow: targetWindow,
                    expectedWorkspaceID: expectedWorkspaceID
                )
                let worktree: GitWorktreeDescriptor
                let initializationReceipt: GitWorktreeCreationReceipt?
                let initializationFallbackReason: WorkspaceRootSeedFallbackReason?
                let expectedOwnerBindingGeneration = await targetWindow.promptManager
                    .workspaceFileContextStore
                    .nextSessionWorktreeOwnershipGeneration(ownerID: targetSessionID)
                try agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: expectedWorkspaceID
                )
                switch request.mode {
                case .none:
                    throw MCPError.internalError("\(operationName) worktree preparation reached an unexpected empty worktree mode.")
                case let .existing(selector):
                    do {
                        worktree = try await resolveExistingWorktree(
                            selector: selector,
                            repo: context.repo,
                            visibleRoots: context.visibleRoots
                        )
                        initializationReceipt = nil
                        initializationFallbackReason = nil
                        try agentModeVM.requireCurrentMCPWorkspaceTarget(
                            target,
                            expectedWorkspaceID: expectedWorkspaceID
                        )
                    } catch let error as GitRepoTargetResolverError {
                        throw MCPError.invalidParams(error.message)
                    }
                case .create:
                    let (result, branch) = try await createWorktree(
                        request: request,
                        context: context,
                        sessionID: targetSessionID,
                        expectedOwnerBindingGeneration: expectedOwnerBindingGeneration,
                        startupContext: startupContext
                    )
                    worktree = result.descriptor
                    createdWorktree = CreatedWorktree(
                        worktreeID: worktree.worktreeID,
                        path: worktree.path,
                        branch: branch,
                        repo: context.repo,
                        visibleRoots: context.visibleRoots
                    )
                    initializationReceipt = result.initializationReceipt
                    initializationFallbackReason = result.initializationFallbackReason
                    try await requirePreBindingCommitAuthority(
                        target: target,
                        expectedWorkspaceID: expectedWorkspaceID,
                        createdWorktree: result.descriptor,
                        repository: context.repo,
                        agentModeVM: agentModeVM
                    )
                    #if DEBUG
                        if let startupContext {
                            var decision = WorktreeStartupInstrumentation.ReceiptCoordinatorDecision()
                            decision.createResultReceiptCount = result.initializationReceipt == nil ? 0 : 1
                            decision.creationFallbackObserved = result.initializationFallbackReason
                            receiptCoordinatorDecision = decision
                            createdReceiptAttemptCorrelationID = startupContext.correlationID
                        }
                    #endif
                }
                try Task.checkCancellation()
                await preBindingCommitObserver?()
                try await requirePreBindingCommitAuthority(
                    target: target,
                    expectedWorkspaceID: expectedWorkspaceID,
                    createdWorktree: request.mode == .create ? worktree : nil,
                    repository: context.repo,
                    agentModeVM: agentModeVM
                )
                let identity = try persistVisualIdentity(for: worktree, request: request)
                let rootPrefix = try MCPWorktreeBindingResolver.repositoryRelativeRootPrefix(
                    logicalRoot: context.logicalRoot,
                    repositoryRoot: context.repo.rootURL
                )
                let binding = MCPWorktreeBindingResolver.makeBinding(
                    worktree: worktree,
                    logicalRoot: context.logicalRoot,
                    repositoryRelativeRootPrefix: rootPrefix,
                    visualLabel: identity.label,
                    visualColorHex: identity.colorHex,
                    replacing: agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID).first {
                        standardizedPath($0.logicalRootPath) == standardizedPath(context.logicalRoot.standardizedFullPath)
                    },
                    source: operationName
                )
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil {
                        guard let correlationID = startupContext?.correlationID else {
                            throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                        }
                        let diagnostics = WorktreeStartupBenchmarkDiagnostics.shared
                        try diagnostics.recordRecoverableStartBinding(
                            correlationID: correlationID,
                            bindingID: binding.id,
                            physicalRootPath: binding.worktreeRootPath
                        )
                        try diagnostics.requireRecoverableStartNotAborted(correlationID: correlationID)
                    }
                #endif
                var desiredBindings = agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID)
                    .filter { standardizedPath($0.logicalRootPath) != standardizedPath(context.logicalRoot.standardizedFullPath) }
                desiredBindings.append(binding)
                let initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = if let initializationReceipt,
                                                                                                    let startupContext
                {
                    [
                        binding.id: WorkspaceRootMaterializationHint(
                            bindingID: binding.id,
                            standardizedTargetPath: binding.worktreeRootPath,
                            creationReceipt: initializationReceipt,
                            correlationID: startupContext.correlationID
                        )
                    ]
                } else {
                    [:]
                }
                #if DEBUG
                    if let startupContext, var decision = receiptCoordinatorDecision {
                        decision.hintCount = initializationHintsByBindingID.count
                        decision.bindingCount = desiredBindings.count
                        if initializationHintsByBindingID[binding.id] != nil {
                            decision.hintKeyedByCreatedBinding = .match
                        } else if initializationReceipt != nil {
                            decision.hintKeyedByCreatedBinding = .mismatch
                        }
                        decision.creationFallbackObserved = initializationFallbackReason
                        receiptCoordinatorDecision = decision
                        WorktreeStartupInstrumentation.recordReceiptCoordinatorDecision(
                            correlationID: startupContext.correlationID,
                            decision: decision
                        )
                    }
                #endif
                try transitionObserver?(
                    targetSessionID,
                    desiredBindings,
                    startupContext,
                    initializationHintsByBindingID
                )
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil,
                       let correlationID = startupContext?.correlationID
                    {
                        try WorktreeStartupBenchmarkDiagnostics.shared.requireRecoverableStartNotAborted(
                            correlationID: correlationID
                        )
                    }
                    let metricTag = startupContext.flatMap {
                        WorktreeStartupInstrumentation.benchmarkMetricTag(correlationID: $0.correlationID)
                    }
                    _ = try await WorktreeStartupInstrumentation.$currentBenchmarkMetricTag.withValue(metricTag) {
                        try await agentModeVM.transitionWorktreeBindings(
                            desiredBindings,
                            forSessionID: targetSessionID,
                            intent: .initialSend,
                            startupContext: startupContext,
                            initializationHintsByBindingID: initializationHintsByBindingID
                        )
                    }
                #else
                    _ = try await agentModeVM.transitionWorktreeBindings(
                        desiredBindings,
                        forSessionID: targetSessionID,
                        intent: .initialSend,
                        startupContext: startupContext,
                        initializationHintsByBindingID: initializationHintsByBindingID
                    )
                #endif
                #if DEBUG
                    if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil,
                       let correlationID = startupContext?.correlationID
                    {
                        try WorktreeStartupBenchmarkDiagnostics.shared.recordRecoverableStartPhase(
                            correlationID: correlationID,
                            phase: .ownershipCommitted
                        )
                        try WorktreeStartupBenchmarkDiagnostics.shared.requireRecoverableStartNotAborted(
                            correlationID: correlationID
                        )
                    }
                #endif
            } catch {
                #if DEBUG
                    if let correlationID = createdReceiptAttemptCorrelationID,
                       let receiptCoordinatorDecision
                    {
                        WorktreeStartupInstrumentation.recordReceiptCoordinatorDecision(
                            correlationID: correlationID,
                            decision: receiptCoordinatorDecision,
                            terminal: true
                        )
                    }
                #endif
                throw preparationError(error)
            }
        }

        try Task.checkCancellation()
        try agentModeVM.requireCurrentMCPWorkspaceTarget(
            target,
            expectedWorkspaceID: expectedWorkspaceID
        )
        let bindings = agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID, tabID: target.tabID)
        if !bindings.isEmpty {
            try await materializeRoots(
                bindings: bindings,
                sessionID: targetSessionID,
                targetWindow: targetWindow
            )
            try Task.checkCancellation()
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: expectedWorkspaceID
            )
        }
        return createdWorktree
    }

    private func requirePreBindingCommitAuthority(
        target: AgentModeViewModel.MCPSessionTarget,
        expectedWorkspaceID: UUID,
        createdWorktree: GitWorktreeDescriptor?,
        repository: GitRepoDescriptor,
        agentModeVM: AgentModeViewModel
    ) async throws {
        do {
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: expectedWorkspaceID
            )
        } catch {
            if let createdWorktree {
                try await removeUncommittedWorktree(createdWorktree, repository: repository)
            }
            throw error
        }
    }

    private func removeUncommittedWorktree(
        _ worktree: GitWorktreeDescriptor,
        repository: GitRepoDescriptor
    ) async throws {
        let runner = CLIProcessRunner(config: CLIProcessConfiguration(
            command: "git",
            workingDirectory: repository.rootPath,
            enableDebugLogging: false
        ))
        let result = try await runner.run(
            args: ["worktree", "remove", "--force", "--", worktree.path],
            stdin: nil,
            outputMode: .none,
            timeout: 30
        )
        guard result.status == 0 else {
            let stderr = String(data: result.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr ?? "git worktree remove failed"
            throw MCPError.internalError(
                "Workspace admission changed before \(operationName) could bind its new worktree, and the uncommitted worktree could not be removed: \(detail)"
            )
        }
    }

    /// The error for a start that the check of its model parameters refuses after its worktree preparation. If the start
    /// created a worktree, the error says that it's still there, because the same start would fail on the branch that now
    /// exists. A start that fails between the creation and that check throws its error as it is. Call this after the
    /// target was discarded.
    func refusalAfterPreparation(
        _ error: Error,
        createdWorktree: CreatedWorktree?,
        target: AgentModeViewModel.MCPSessionTarget,
        discardResult: AgentModeViewModel.MCPSessionTargetDiscardResult,
        agentModeVM: AgentModeViewModel
    ) async -> Error {
        guard let createdWorktree, !(error is CancellationError) else { return error }
        let reuseAdvice = await worktreeReuseAdvice(for: createdWorktree)
        // The resolver can also answer a cancelled Git call with a refusal.
        guard !Task.isCancelled else { return CancellationError() }
        // A tab that existed before the start keeps its session, and with it the new worktree.
        let isBound = target.sessionID.map { sessionID in
            agentModeVM.worktreeBindings(forAgentSessionID: sessionID, tabID: target.tabID)
                .contains { $0.worktreeID == createdWorktree.worktreeID }
        } ?? false
        var tabNotice: String?
        if discardResult != .complete || isBound {
            tabNotice = (discardResult == .complete ? "" : "RepoPrompt couldn't finish removing the agent session of this start. ")
                + "The tab of this start may still use them. If it's open, close it or give it another worktree before you "
                + "remove them."
        }
        let keptLines = """
        No agent was started and no message was sent. RepoPrompt didn't remove the worktree and branch that this start created:
        path: \(createdWorktree.path)
        branch: \(createdWorktree.branch ?? "none")
        worktree_id: \(createdWorktree.worktreeID)
        """
        // The commands have placeholders, so that a name with a space or a shell character isn't pasted unquoted.
        // The path names the repository for `manage_worktree`, whose default can be another worktree of the calling tab.
        // `@current` keeps a path whole that itself ends like a tree specifier, such as `/work/app@main`.
        let nextSteps = """
        \(reuseAdvice)
        To inspect them, call manage_worktree with op=list and repo_root=<path>@current.
        To remove them, check the worktree for local changes first. Then run `git worktree remove -- <path>` in another \
        checkout of the repository and, if nothing else needs the branch, `git branch -d -- <branch>`. Quote both values for \
        your shell. Git deletes the branch only if its commits are also in its upstream or, without an upstream, in the \
        checkout where you run the command.
        """
        let keptWorktree = [[keptLines, tabNotice].compactMap(\.self).joined(separator: "\n"), nextSteps]
            .joined(separator: "\n\n")
        switch error as? MCPError {
        case let .invalidParams(reason?):
            return MCPError.invalidParams("\(reason)\n\n\(keptWorktree)")
        case let .internalError(reason?):
            return MCPError.internalError("\(reason)\n\n\(keptWorktree)")
        default:
            return MCPError.invalidParams("\(mcpErrorRenderingText(error))\n\n\(keptWorktree)")
        }
    }

    /// Asks what a start with this `worktree_id` asks. It refuses if the workspace has only a folder inside the repository.
    private func worktreeReuseAdvice(for createdWorktree: CreatedWorktree) async -> String {
        do {
            _ = try await resolveExistingWorktree(
                selector: "@id:\(createdWorktree.worktreeID)",
                repo: createdWorktree.repo,
                visibleRoots: createdWorktree.visibleRoots
            )
            return "To reuse them, correct the call and pass worktree_id instead of worktree_create, worktree_branch, "
                + "worktree_base_ref, worktree_path, and allow_external_worktree_path."
        } catch let refusal as GitRepoTargetResolverError {
            return "A start can't reuse them by worktree_id: \(refusal.message)"
        } catch {
            return "RepoPrompt couldn't check whether a start can reuse them by worktree_id: \(mcpErrorRenderingText(error))"
        }
    }

    func providerStartError(
        _ error: Error,
        targetSessionID: UUID?,
        agentModeVM: AgentModeViewModel
    ) -> Error {
        if error is CancellationError {
            return error
        }
        guard let targetSessionID else { return error }
        let bindings = agentModeVM.worktreeBindings(forAgentSessionID: targetSessionID)
        guard let binding = bindings.first else { return error }
        let label = binding.visualLabel ?? binding.worktreeName ?? binding.branch ?? binding.worktreeID
        let message = mcpErrorRenderingText(error)
        return MCPError.invalidParams(
            "Agent provider start failed after binding worktree '\(label)' at \(binding.worktreeRootPath). The worktree was not removed; use manage_worktree list to inspect or recover it. Error: \(message)"
        )
    }

    private func parseOptionalBool(_ value: Value?, name: String) throws -> Bool? {
        guard let value else { return nil }
        switch value {
        case .null:
            return nil
        default:
            if let parsed = AgentMCPToolHelpers.parseBool(value) {
                return parsed
            }
            throw MCPError.invalidParams("\(name) must be a boolean.")
        }
    }

    private func materializeRoots(
        bindings: [AgentSessionWorktreeBinding],
        sessionID: UUID,
        targetWindow: WindowState
    ) async throws {
        let store = targetWindow.promptManager.workspaceFileContextStore
        let physicalRootPaths = Set(bindings.map {
            standardizedPath($0.worktreeRootPath)
        })
        let bindingFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings)
        let alreadyInstalled = await store.installedSessionWorktreeRoots(
            ownerID: sessionID,
            bindingFingerprint: bindingFingerprint,
            physicalRootPaths: physicalRootPaths
        )
        if alreadyInstalled != nil {
            return
        }

        let projection = await targetWindow.mcpServer.materializeWorkspaceBindingProjection(
            sessionID: sessionID,
            bindings: bindings
        )
        guard let projection, !projection.isEmpty, projection.isFullyMaterialized else {
            throw MCPError.invalidParams("Failed to materialize the bound worktree root for \(operationName).")
        }
    }

    private func resolveRepositoryContext(
        request: Request,
        target: AgentModeViewModel.MCPSessionTarget,
        targetWindow: WindowState,
        expectedWorkspaceID: UUID
    ) async throws -> RepositoryContext {
        guard let expectedWorkspace = targetWindow.workspaceManager.workspace(withID: expectedWorkspaceID) else {
            throw MCPError.invalidParams("The captured workspace is no longer available for \(operationName) worktree binding.")
        }
        let store = targetWindow.promptManager.workspaceFileContextStore
        let visibleRoots = await store.rootRefs(scope: .visibleWorkspace)
        try targetWindow.agentModeViewModel.requireCurrentMCPWorkspaceTarget(
            target,
            expectedWorkspaceID: expectedWorkspaceID
        )
        let discoveryRoots = Self.repositoryDiscoveryRoots(
            primaryRoot: expectedWorkspace.repoPaths.first,
            visibleRoots: visibleRoots
        )
        var seen = Set<String>()
        let candidates = await MCPWorktreeBindingResolver(
            vcsService: vcsService,
            gitTargetResolver: gitTargetResolver
        ).rootRepositories(discoveryRoots).filter { seen.insert($0.repo.rootPath.lowercased()).inserted }
        guard let defaultCandidate = candidates.first else {
            throw MCPError.invalidParams("No Git repository found in loaded roots for \(operationName) worktree binding.")
        }
        let repos = candidates.map(\.repo)
        let repo: GitRepoDescriptor
        var explicitLogicalRoot: WorkspaceRootRef?
        if let rawRepoRoot = request.repoRoot {
            explicitLogicalRoot = MCPWorktreeBindingResolver.explicitLogicalRoot(for: rawRepoRoot, in: visibleRoots)
            do {
                repo = try await gitTargetResolver.resolveRepoRootToken(
                    rawRepoRoot,
                    allRepos: repos,
                    visibleRoots: visibleRoots,
                    defaultRepo: defaultCandidate.repo
                )
            } catch let error as GitRepoTargetResolverError {
                throw MCPError.invalidParams(error.message)
            }
        } else {
            repo = defaultCandidate.repo
            explicitLogicalRoot = defaultCandidate.logicalRoot
        }
        let logicalRoot = try await logicalRoot(
            for: repo,
            explicitLogicalRoot: explicitLogicalRoot,
            visibleRoots: discoveryRoots
        )
        return RepositoryContext(
            repo: repo,
            visibleRoots: visibleRoots,
            logicalRoot: logicalRoot
        )
    }

    /// Repository selection is the authority boundary for the resulting logical-root binding. Searching sibling
    /// workspace repositories could bind a foreign worktree under that root.
    private func resolveExistingWorktree(
        selector: String,
        repo: GitRepoDescriptor,
        visibleRoots: [WorkspaceRootRef]
    ) async throws -> GitWorktreeDescriptor {
        try await gitTargetResolver.resolveWorktree(
            selector: selector,
            repo: repo,
            allRepos: [repo],
            authorizedRoots: visibleRoots
        )
    }

    private func validateRuntimeRoot(
        _ logicalRoot: WorkspaceRootRef,
        targetWindow: WindowState,
        expectedWorkspaceID: UUID
    ) throws {
        guard let primaryRoot = targetWindow.workspaceManager.workspace(withID: expectedWorkspaceID)?.repoPaths.first else {
            return
        }
        let primary = standardizedPath((primaryRoot as NSString).expandingTildeInPath)
        guard standardizedPath(logicalRoot.standardizedFullPath) == primary else {
            throw MCPError.invalidParams(
                "\(operationName) worktree binding currently supports the primary workspace root only. Requested root '\(logicalRoot.name)' at \(logicalRoot.standardizedFullPath), but the provider runtime cwd resolves from primary root \(primary)."
            )
        }
    }

    private func createWorktree(
        request: Request,
        context: RepositoryContext,
        sessionID: UUID,
        expectedOwnerBindingGeneration: UInt64,
        startupContext: WorktreeStartupContext?
    ) async throws -> (result: GitWorktreeCreateResult, branch: String?) {
        let existingWorktrees = try await vcsService.listGitWorktrees(at: context.repo.rootURL)
        let mainRootPath = existingWorktrees.first(where: \.isMain)?.path ?? context.repo.rootPath
        let plan = try GitWorktreeDefaultPathPlanner.plan(
            GitWorktreeDefaultPathPlanner.Request(
                mainWorktreeRoot: URL(fileURLWithPath: mainRootPath),
                existingWorktreeRoots: existingWorktrees.map { URL(fileURLWithPath: $0.path) },
                explicitPath: request.path,
                branch: request.branch,
                baseRef: request.baseRef,
                detach: false,
                force: false,
                allowExternalPath: request.allowExternalPath,
                purpose: .agentStart(sessionID: sessionID.uuidString)
            )
        )
        #if DEBUG
            var benchmarkMetricTag: WorktreeStartupInstrumentation.BenchmarkMetricTag?
            if let pending = WorktreeStartupBenchmarkDiagnostics.currentPendingStart {
                guard request.path == nil, !request.allowExternalPath else {
                    throw MCPError.invalidParams("Benchmark worktree starts require the default app-managed destination.")
                }
                guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: context.repo.rootURL) else {
                    throw MCPError.invalidParams("Benchmark repository identity could not be resolved.")
                }
                let preflight = try WorktreeStartupBenchmarkDiagnostics.shared.preflight(token: pending.token)
                let repository = GitWorktreeIdentity.repositoryIdentity(
                    commonGitDir: layout.commonDir,
                    mainWorktreeRoot: URL(fileURLWithPath: mainRootPath)
                )
                let destination = plan.path.standardizedFileURL.path
                let container = plan.appManagedContainer.standardizedFileURL.path
                guard destination.hasPrefix(container + "/") else {
                    throw MCPError.invalidParams("Benchmark worktree destination is not app-managed.")
                }
                let validated = DebugWorktreeStartupBenchmarkValidatedStart(
                    scope: preflight.expectedStart.rootIdentity.scope,
                    logicalRootID: context.logicalRoot.id,
                    standardizedLogicalRootPath: context.logicalRoot.standardizedFullPath,
                    repositoryID: repository.repositoryID,
                    repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
                    requestedBranch: request.branch,
                    requestedBaseRef: request.baseRef,
                    standardizedDestinationPath: destination,
                    standardizedAppManagedContainerPath: container,
                    destinationID: GitWorktreeIdentity.worktreeID(
                        repositoryID: repository.repositoryID,
                        gitDir: nil,
                        isMain: false,
                        path: plan.path
                    ),
                    agentSessionID: sessionID,
                    startAttemptID: pending.startAttemptID
                )
                let consumption = try WorktreeStartupBenchmarkDiagnostics.shared.consume(
                    token: pending.token,
                    validatedStart: validated
                )
                guard startupContext?.agentSessionID == sessionID,
                      startupContext?.correlationID == consumption.correlationID
                else {
                    throw MCPError.invalidParams("Benchmark start correlation did not match its Agent session.")
                }
                benchmarkMetricTag = consumption.metricTag
            }
        #endif
        let initializationContext: GitWorktreeInitializationContext? = if let startupContext,
                                                                          startupContext.flags.observeDiffSeededWorktreeStartup
        {
            try GitWorktreeInitializationContext(
                agentSessionID: sessionID,
                correlationID: startupContext.correlationID,
                logicalRootPath: context.logicalRoot.standardizedFullPath,
                expectedOwnerBindingGeneration: expectedOwnerBindingGeneration,
                repositoryRelativeRootPrefix: MCPWorktreeBindingResolver.repositoryRelativeRootPrefix(
                    logicalRoot: context.logicalRoot,
                    repositoryRoot: context.repo.rootURL
                ),
                observeReceipt: true
            )
        } else {
            nil
        }
        let result: GitWorktreeCreateResult
        #if DEBUG
            result = try await WorktreeStartupInstrumentation.$currentBenchmarkMetricTag.withValue(benchmarkMetricTag) {
                try await vcsService.createGitWorktreeWithResult(
                    request: plan.createRequest,
                    at: context.repo.rootURL,
                    initializationContext: initializationContext
                )
            }
            if WorktreeStartupBenchmarkDiagnostics.currentPendingStart != nil {
                guard let correlationID = startupContext?.correlationID else {
                    throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                }
                let descriptor = result.descriptor
                guard let head = descriptor.head else {
                    throw DebugWorktreeStartupBenchmarkError.invalidRecovery
                }
                let diagnostics = WorktreeStartupBenchmarkDiagnostics.shared
                try diagnostics.recordRecoverableStartWorktree(
                    correlationID: correlationID,
                    worktreeID: descriptor.worktreeID,
                    repositoryID: descriptor.repository.repositoryID,
                    repositoryKey: descriptor.repository.repoKey,
                    branch: descriptor.branch,
                    head: head,
                    physicalPath: descriptor.path
                )
                try diagnostics.requireRecoverableStartNotAborted(correlationID: correlationID)
            }
        #else
            result = try await vcsService.createGitWorktreeWithResult(
                request: plan.createRequest,
                at: context.repo.rootURL,
                initializationContext: initializationContext
            )
        #endif
        // A repository hook can detach the new checkout, which leaves the planned branch behind.
        return (result, result.descriptor.branch ?? plan.branch)
    }

    private func persistVisualIdentity(
        for worktree: GitWorktreeDescriptor,
        request: Request
    ) throws -> WorktreeVisualIdentity {
        let label = request.label ?? fallbackLabel(for: worktree)
        do {
            return try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
                repositoryID: worktree.repository.repositoryID,
                worktreeID: worktree.worktreeID,
                label: label,
                colorHex: request.color
            )
        } catch let error as GlobalSettingsStore.WorktreeVisualIdentityError {
            throw MCPError.invalidParams("Invalid worktree visual identity: \(error)")
        }
    }

    private func preparationError(_ error: Error) -> Error {
        if error is CancellationError {
            return error
        }
        if error is MCPError {
            return error
        }
        let message = mcpErrorRenderingText(error)
        return MCPError.invalidParams("\(operationName) worktree preparation failed: \(message)")
    }

    private func logicalRoot(
        for repo: GitRepoDescriptor,
        explicitLogicalRoot: WorkspaceRootRef?,
        visibleRoots: [WorkspaceRootRef]
    ) async throws -> WorkspaceRootRef {
        if let explicitLogicalRoot {
            return explicitLogicalRoot
        }
        for root in visibleRoots {
            if let resolved = await vcsService.resolveRepo(from: URL(fileURLWithPath: root.standardizedFullPath)),
               GitRepoRootAuthorization.canonicalPath(resolved.rootURL.path) == GitRepoRootAuthorization.canonicalPath(repo.rootPath)
            {
                return root
            }
        }
        if let exact = visibleRoots.first(where: {
            standardizedPath($0.standardizedFullPath) == standardizedPath(repo.rootPath)
        }) {
            return exact
        }
        if let first = visibleRoots.first {
            return first
        }
        throw MCPError.invalidParams("No visible workspace root is available for \(operationName) worktree binding.")
    }

    /// Provider startup treats the declared workspace root as primary even when file-root load order differs.
    /// Preserve sibling order so only the implicit default changes.
    static func repositoryDiscoveryRoots(
        primaryRoot: String?,
        visibleRoots: [WorkspaceRootRef]
    ) -> [WorkspaceRootRef] {
        guard let primaryRoot else {
            return visibleRoots
        }
        let primaryPath = GitRepoRootAuthorization.canonicalPath(primaryRoot)
        guard let primaryIndex = visibleRoots.firstIndex(where: {
            GitRepoRootAuthorization.canonicalPath($0.standardizedFullPath) == primaryPath
        }), primaryIndex != visibleRoots.startIndex else {
            return visibleRoots
        }
        var ordered = visibleRoots
        let primary = ordered.remove(at: primaryIndex)
        ordered.insert(primary, at: ordered.startIndex)
        return ordered
    }

    private func explicitWorktreePath(from value: Value?) throws -> URL? {
        guard let raw = AgentMCPToolHelpers.normalizedString(value) else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        guard standardized.hasPrefix("/") else {
            throw MCPError.invalidParams("worktree_path must be absolute or use ~/ for \(operationName).")
        }
        return URL(fileURLWithPath: standardized)
    }

    private func fallbackLabel(for worktree: GitWorktreeDescriptor) -> String? {
        GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
            sessionName: nil,
            worktreeName: worktree.name,
            branch: worktree.branch,
            isMain: worktree.isMain
        )
    }

    private func standardizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
